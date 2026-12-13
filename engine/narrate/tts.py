"""Kokoro-82M text-to-speech engine: model management, chunking, synthesis, encoding."""
from __future__ import annotations

import ctypes
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.request
from dataclasses import dataclass
from typing import Callable

import numpy as np
import soundfile as sf

from . import pronounce

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The app sets NARRATE_MODEL_DIR (~/Library/Application Support/Narrate/models); fall back to ./models for dev runs.
MODEL_DIR = os.environ.get("NARRATE_MODEL_DIR") or os.path.join(ROOT, "models")
MODEL_BASE = "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.1/"  # v1.1 files expose phoneme durations
MODEL_FILES = {"kokoro-v1.0.onnx": 325_505_369, "voices-v1.0.bin": 28_214_398}
SAMPLE_RATE = 24_000


@dataclass
class Word:
    text: str
    start: float
    end: float


@dataclass(frozen=True)
class Voice:
    id: str
    name: str
    accent: str      # "US" | "UK"
    gender: str      # "F" | "M"
    grade: str       # Kokoro's published quality grade
    note: str

    @property
    def lang(self) -> str:
        return "en-gb" if self.accent == "UK" else "en-us"


# Curated English voices, ordered by Kokoro's published quality grades.
VOICES: list[Voice] = [
    Voice("af_heart",    "Heart",    "US", "F", "A",  "Warm, natural, the flagship voice"),
    Voice("af_bella",    "Bella",    "US", "F", "A-", "Bright and expressive"),
    Voice("af_nicole",   "Nicole",   "US", "F", "B-", "Soft, intimate, ASMR-like"),
    Voice("bf_emma",     "Emma",     "UK", "F", "B-", "Calm British narrator"),
    Voice("af_aoede",    "Aoede",    "US", "F", "C+", "Clear and even"),
    Voice("af_kore",     "Kore",     "US", "F", "C+", "Crisp, slightly formal"),
    Voice("af_sarah",    "Sarah",    "US", "F", "C+", "Friendly and light"),
    Voice("am_fenrir",   "Fenrir",   "US", "M", "C+", "Deep, steady"),
    Voice("am_michael",  "Michael",  "US", "M", "C+", "Neutral newsreader"),
    Voice("am_puck",     "Puck",     "US", "M", "C+", "Youthful, energetic"),
    Voice("bf_isabella", "Isabella", "UK", "F", "C",  "Measured British"),
    Voice("bm_george",   "George",   "UK", "M", "C",  "Classic British narrator"),
    Voice("bm_fable",    "Fable",    "UK", "M", "C",  "Storyteller tone"),
    Voice("am_echo",     "Echo",     "US", "M", "D",  "Relaxed baritone"),
    Voice("bm_lewis",    "Lewis",    "UK", "M", "D+", "Gruff, characterful"),
    Voice("bm_daniel",   "Daniel",   "UK", "M", "D",  "Low and quiet"),
]
VOICE_BY_ID = {v.id: v for v in VOICES}

SAMPLE_TEXT = ("Hi, I'm {name}. I can read your documents aloud, "
               "from a single page to an entire book, right here on your Mac.")


# ------------------------------------------------------------------ model files

def model_ready() -> bool:
    return all(os.path.isfile(os.path.join(MODEL_DIR, f)) and
               os.path.getsize(os.path.join(MODEL_DIR, f)) == size
               for f, size in MODEL_FILES.items())


def download_model(progress: Callable[[str, float], None]) -> None:
    """Fetch model files (~340 MB) with a progress callback (label, 0..1)."""
    os.makedirs(MODEL_DIR, exist_ok=True)
    total = sum(MODEL_FILES.values())
    done = 0
    for fname, size in MODEL_FILES.items():
        dest = os.path.join(MODEL_DIR, fname)
        if os.path.isfile(dest) and os.path.getsize(dest) == size:
            done += size
            continue
        tmp = dest + ".part"
        req = urllib.request.Request(MODEL_BASE + fname, headers={"User-Agent": "narrate/1.0"})
        with urllib.request.urlopen(req) as r, open(tmp, "wb") as f:
            while chunk := r.read(1 << 20):
                f.write(chunk)
                done += len(chunk)
                progress(f"Downloading {fname}", done / total)
        os.replace(tmp, dest)
    progress("Ready", 1.0)


# ------------------------------------------------------------------ chunking

_SENT = re.compile(r"(?<=[.!?…])\s+(?=[\"'(\[]?[A-Z0-9])|(?<=[.!?…][\"')\]])\s+")
MAX_CHUNK = 320  # chars; keeps prosody steady and well under Kokoro's context limit


_ABBR = re.compile(r"\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|Mt|vs|etc|e\.g|i\.e|Fig|No|Vol|pp|approx)\.$", re.I)


def split_sentences(paragraph: str) -> list[str]:
    out: list[str] = []
    for s in (x.strip() for x in _SENT.split(paragraph)):
        if not s:
            continue
        if out and _ABBR.search(out[-1]):           # "Dr." + "Smith ..." was a false split
            out[-1] = out[-1] + " " + s
        else:
            out.append(s)
    return out


def chunk_paragraph(paragraph: str, max_chunk: int = MAX_CHUNK) -> list[str]:
    sentences = split_sentences(paragraph)
    chunks: list[str] = []
    cur = ""
    for s in sentences:
        if len(s) > max_chunk:                      # runaway sentence: split on clauses
            parts = re.split(r"(?<=[,;:])\s+", s)
            for p in parts:
                if cur and len(cur) + len(p) + 1 > max_chunk:
                    chunks.append(cur); cur = ""
                cur = (cur + " " + p).strip()
            continue
        if cur and len(cur) + len(s) + 1 > max_chunk:
            chunks.append(cur); cur = ""
        cur = (cur + " " + s).strip()
    if cur:
        chunks.append(cur)
    return chunks


# ------------------------------------------------------------------ engine

def _espeak_config():
    """espeak-ng keeps its data path in a 160-byte buffer. Inside an app bundle in a deep folder the
    path overflows, espeak silently falls back to a nonexistent built-in path and exits the process.
    When that would happen, keep a copy of the (19 MB) data next to the models, at a short path.
    (phonemizer resolves symlinks, so it has to be a real directory.)"""
    import shutil
    import espeakng_loader
    from kokoro_onnx.config import EspeakConfig
    real = espeakng_loader.get_data_path()
    if len(real) < 140:
        return None
    short = os.path.join(os.path.dirname(MODEL_DIR), "espeak-ng-data")
    marker = os.path.join(short, "phontab")
    if not os.path.isfile(marker) or os.path.getsize(marker) != os.path.getsize(os.path.join(real, "phontab")):
        shutil.rmtree(short, ignore_errors=True)
        shutil.copytree(real, short)
    return EspeakConfig(lib_path=espeakng_loader.get_library_path(), data_path=short)


def _espeak_paths() -> tuple[str, str] | None:
    """(library, data folder) for espeak-ng, at a path short enough for it (see `_espeak_config`)."""
    try:
        import espeakng_loader
    except ImportError:
        return None
    cfg = _espeak_config()
    return espeakng_loader.get_library_path(), (cfg.data_path if cfg else espeakng_loader.get_data_path())


class Engine:
    """Kokoro: the standard voices. Fast (≈5× real time) with exact word timings."""
    sample_rate = SAMPLE_RATE

    def __init__(self) -> None:
        self._kokoro = None
        # Low power: two threads instead of one per core, about half the speed for a third of the
        # CPU. Changing it swaps the model session before the next chunk (`_get`).
        self.low_power = False
        self._built_low: bool | None = None
        self._lock = threading.Lock()
        self._g2ps: dict[bool, pronounce.G2P] = {}
        # The app keeps the user's pronunciation list next to the models folder.
        self.lexicon = pronounce.Lexicon(os.path.join(os.path.dirname(MODEL_DIR), "pronunciations.json"))
        self.packs = {name: pronounce.Pack(os.path.join(os.path.dirname(__file__), "packs", f"{name}.tsv"))
                      for name in ("biblical",)}

    def _get(self):
        with self._lock:
            low = self.low_power
            if self._kokoro is None or self._built_low != low:
                import onnxruntime as ort
                from kokoro_onnx import Kokoro
                so = ort.SessionOptions()
                cores = os.cpu_count() or 4
                so.intra_op_num_threads = min(2, cores) if low else max(1, cores - 1)
                # Threads that sleep between steps instead of spinning: on a 10-core M-series Mac this
                # was a little faster and used a third less CPU (6.3× real time at 580% vs 5.8× at 830%).
                so.add_session_config_entry("session.intra_op.allow_spinning", "0")
                sess = ort.InferenceSession(os.path.join(MODEL_DIR, "kokoro-v1.0.onnx"), so,
                                            providers=["CPUExecutionProvider"])
                self._kokoro = Kokoro.from_session(sess, os.path.join(MODEL_DIR, "voices-v1.0.bin"),
                                                   espeak_config=_espeak_config())
                self._built_low = low
            return self._kokoro

    def warm_up(self) -> None:
        self._get()
        self.g2p("am_fenrir").load()                 # spaCy + the pronunciation dictionary, ~1 s

    # -- pronunciation -------------------------------------------------------

    def g2p(self, voice_id: str) -> "pronounce.G2P":
        """The grapheme-to-phoneme converter for a voice's accent (made on first use)."""
        british = VOICE_BY_ID[voice_id].accent == "UK" if voice_id in VOICE_BY_ID else False
        with self._lock:
            g = self._g2ps.get(british)
            if g is None:
                g = self._g2ps[british] = pronounce.G2P(british, _espeak_paths())
        return g

    def refresh_lexicon(self) -> None:
        self.lexicon.refresh(self.g2p("am_fenrir"))

    def pronunciation_key(self, text: str) -> str:
        """Everything besides the text itself that decides how `text` is spoken, for cache keys."""
        self.refresh_lexicon()
        pack = self.pack()
        return f"{pronounce.VERSION}|{self.lexicon.signature(text)}|{pack.signature(text) if pack else ''}"

    def pack(self, names=None) -> "pronounce.Pack | None":
        """The word pack that is switched on (or named), loaded; None when there is none."""
        for name in (self.lexicon.packs if names is None else names):
            if name in self.packs:
                return self.packs[name].load()
        return None

    def phonemes(self, words: list[str], voice_id: str, lexicon=None) -> list[str]:
        """Phonemes for each whitespace-separated word (several spoken words, or "")."""
        if lexicon is None:
            self.refresh_lexicon()
            lexicon = self.lexicon
        return pronounce.word_phonemes(words, self.g2p(voice_id), lexicon, self.pack(lexicon.packs))

    # -- synthesis -------------------------------------------------------------

    def synth(self, text: str, voice_id: str, speed: float = 1.0, lexicon=None) -> np.ndarray:
        return self.synth_timed(text, voice_id, speed, lexicon)[0]

    def synth_timed(self, text: str, voice_id: str, speed: float = 1.0,
                    lexicon=None) -> tuple[np.ndarray, list[Word]]:
        """Audio plus one (word, start, end) per whitespace-separated word of `text`.

        The phonemes are made here, word by word (see `pronounce`), and handed to Kokoro as phonemes,
        so every phoneme Kokoro times is known to belong to one text word."""
        v = VOICE_BY_ID[voice_id]
        words = text.split()
        per_word = self.phonemes(words, voice_id, lexicon)
        kokoro = self._get()
        vocab = kokoro.tokenizer.vocab
        chars: list[str] = []
        owner: list[int] = []
        for wi, ps in enumerate(per_word):
            ps = "".join(c for c in " ".join(ps.split()) if c in vocab)
            if not ps.strip():
                continue
            if chars:
                chars.append(" "); owner.append(-1)
            for c in ps:
                chars.append(c); owner.append(-1 if c == " " else wi)
        full = "".join(chars)
        if not any(c not in pronounce._PUNCT_PHONEMES for c in full):
            # Nothing speakable ("• • •", a row of symbols): a short beat of silence is the right reading.
            audio = np.zeros(int(SAMPLE_RATE * max(0.3, 0.1 * len(words))), np.float32)
            return audio, self._even(words, len(audio) / SAMPLE_RATE)
        audio, _, timings = kokoro.create_timed(full, voice=v.id, speed=speed, is_phonemes=True)
        audio = audio.astype(np.float32)
        if not timings:
            total = len(audio) / SAMPLE_RATE
            return audio, self._even(words, total)
        # Walk Kokoro's phoneme timings along our phoneme string. Kokoro may drop the spaces where it
        # split a long chunk into batches, and the very last phoneme, so match characters, not indices.
        first = [None] * len(words)
        last = [None] * len(words)
        p = 0
        for t in timings:
            while p < len(full) and full[p] != t.phoneme:
                p += 1
            if p >= len(full):
                break
            wi = owner[p]
            p += 1
            if wi < 0 or t.phoneme in pronounce._PUNCT_PHONEMES:
                continue
            if first[wi] is None:
                first[wi] = t.start
            last[wi] = t.end
        out: list[Word] = []
        prev_end = 0.0
        for i, w in enumerate(words):
            if first[i] is None:                      # punctuation, a symbol: no time of its own
                start = end = prev_end
            else:
                start, end = first[i], last[i]
            out.append(Word(w, start, max(end, start + 0.05)))
            prev_end = max(prev_end, end)
        return audio, out

    @staticmethod
    def _even(words: list[str], total: float) -> list[Word]:
        step = total / max(1, len(words))
        return [Word(w, i * step, (i + 1) * step) for i, w in enumerate(words)]

    def sample(self, voice_id: str, speed: float = 1.0) -> np.ndarray:
        return self.synth(SAMPLE_TEXT.format(name=VOICE_BY_ID[voice_id].name), voice_id, speed)

    # -- streaming narration ------------------------------------------------

    @staticmethod
    def plan(paragraphs: list[str], max_chunk: int = MAX_CHUNK) -> list[dict]:
        """Split paragraphs into synthesis chunks. Chunks split on whitespace only, so the words of a
        paragraph's chunks, concatenated, are exactly `paragraph.split()` — the app relies on that
        to map chunk timings onto the text it already has."""
        out = []
        for pi, p in enumerate(paragraphs):
            offset = 0
            for text in chunk_paragraph(p, max_chunk):
                n = len(text.split())
                out.append({"index": len(out), "paragraph": pi, "word_offset": offset, "words": n, "text": text})
                offset += n
        return out



def synth_chunks(backend, plan: list[dict], ks: list[int], voice_id: str, speed: float) -> list[tuple[np.ndarray, list[Word]]]:
    """`synth_chunk` for several chunks; backends that batch (`synth_timed_many`) do them together."""
    many = getattr(backend, "synth_timed_many", None)
    if many is None or len(ks) == 1:
        return [synth_chunk(backend, plan, k, voice_id, speed) for k in ks]
    results = many([plan[k]["text"] for k in ks], voice_id, speed)
    return [_finish_chunk(backend, plan, k, audio, timed) for k, (audio, timed) in zip(ks, results)]


def synth_chunk(backend, plan: list[dict], k: int, voice_id: str, speed: float) -> tuple[np.ndarray, list[Word]]:
    """Audio for chunk k with its leading pause baked in (so concatenating chunks in order is the
    final narration), plus word timings relative to the chunk start. `backend` is the Kokoro
    `Engine` — anything with `sample_rate` and `synth_timed`."""
    audio, timed = backend.synth_timed(plan[k]["text"], voice_id, speed)
    return _finish_chunk(backend, plan, k, audio, timed)


def chunk_pause(plan: list[dict], k: int) -> float:
    """Seconds of silence baked in ahead of chunk k: a breath between sentences, more between paragraphs."""
    if k == 0:
        return 0.0
    return 0.55 if plan[k - 1]["paragraph"] != plan[k]["paragraph"] else 0.18


def silent_chunk(backend, plan: list[dict], k: int) -> tuple[np.ndarray, list[Word]]:
    """Stand-in for a chunk that couldn't be synthesized: silence about as long as reading it would
    take, words evenly spaced, so the book still finishes and the read-along stays in step."""
    words = plan[k]["text"].split()
    total = max(0.5, 0.35 * len(words))
    step = total / max(1, len(words))
    audio = np.zeros(int(backend.sample_rate * total), np.float32)
    return _finish_chunk(backend, plan, k, audio, [Word(w, i * step, (i + 1) * step) for i, w in enumerate(words)])


def _finish_chunk(backend, plan: list[dict], k: int, audio: np.ndarray, timed: list[Word]) -> tuple[np.ndarray, list[Word]]:
    pause = chunk_pause(plan, k)
    peak = float(np.abs(audio).max()) or 1.0
    audio = audio * min(1.0, 0.95 / peak)              # gentle peak normalisation, never clips
    if pause:
        audio = np.concatenate([np.zeros(int(backend.sample_rate * pause), np.float32), audio])
    words = [Word(w.text, round(pause + w.start, 3), round(pause + w.end, 3)) for w in timed]
    return audio, words


# ------------------------------------------------------------------ encoding

def ffmpeg() -> str | None:
    # GUI apps get a minimal PATH, so also look where Homebrew / MacPorts put it.
    found = shutil.which("ffmpeg")
    if found:
        return found
    for cand in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"):
        if os.access(cand, os.X_OK):
            return cand
    return None


# HE-AAC through Apple's own encoder (AudioToolbox's ExtAudioFile, via ctypes), so compact audio needs
# nothing installed. Speech at 32 kbps mono is under half the size of the MP3, and the .m4a records
# the encoder's priming frames, so AVFoundation plays it back sample-accurately against the timings.
AAC_BITRATE = 32_000


def _fourcc(code: str) -> int:
    return int.from_bytes(code.encode("ascii"), "big")


class _ASBD(ctypes.Structure):                      # AudioStreamBasicDescription
    _fields_ = [("mSampleRate", ctypes.c_double), ("mFormatID", ctypes.c_uint32),
                ("mFormatFlags", ctypes.c_uint32), ("mBytesPerPacket", ctypes.c_uint32),
                ("mFramesPerPacket", ctypes.c_uint32), ("mBytesPerFrame", ctypes.c_uint32),
                ("mChannelsPerFrame", ctypes.c_uint32), ("mBitsPerChannel", ctypes.c_uint32),
                ("mReserved", ctypes.c_uint32)]


class _AudioBuffer(ctypes.Structure):
    _fields_ = [("mNumberChannels", ctypes.c_uint32), ("mDataByteSize", ctypes.c_uint32),
                ("mData", ctypes.c_void_p)]


class _AudioBufferList(ctypes.Structure):         # with room for exactly one buffer: mono, interleaved
    _fields_ = [("mNumberBuffers", ctypes.c_uint32), ("mBuffers", _AudioBuffer * 1)]


_toolbox = None


def _audio_toolbox():
    """(AudioToolbox, CoreFoundation) with the signatures we call declared; raises OSError off a Mac."""
    global _toolbox
    if _toolbox is None:
        at = ctypes.CDLL("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox")
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        vp, u32 = ctypes.c_void_p, ctypes.c_uint32
        for name, args in (
                ("ExtAudioFileCreateWithURL", [vp, u32, ctypes.POINTER(_ASBD), vp, u32, ctypes.POINTER(vp)]),
                ("ExtAudioFileSetProperty", [vp, u32, u32, vp]),
                ("ExtAudioFileGetProperty", [vp, u32, ctypes.POINTER(u32), vp]),
                ("ExtAudioFileWrite", [vp, u32, ctypes.POINTER(_AudioBufferList)]),
                ("ExtAudioFileDispose", [vp]),
                ("AudioConverterSetProperty", [vp, u32, u32, vp])):
            fn = getattr(at, name)
            fn.argtypes, fn.restype = args, ctypes.c_int32          # OSStatus
        cf.CFURLCreateFromFileSystemRepresentation.argtypes = [vp, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool]
        cf.CFURLCreateFromFileSystemRepresentation.restype = vp
        cf.CFRelease.argtypes, cf.CFRelease.restype = [vp], None
        _toolbox = at, cf
    return _toolbox


def _check(status: int, doing: str) -> None:
    if status:
        code = status.to_bytes(4, "big", signed=True)
        shown = f"'{code.decode()}'" if all(32 <= b < 127 for b in code) else str(status)
        raise RuntimeError(f"AudioToolbox failed while {doing} (OSStatus {shown})")


class AACWriter:
    """Streams 16-bit mono PCM into an HE-AAC .m4a. write() as often as you like; close() finishes
    the file (and raises if that fails); abort() just lets go. Encoder memory doesn't grow with length."""

    def __init__(self, path: str, sr: int = SAMPLE_RATE, bitrate: int = AAC_BITRATE) -> None:
        self._at, cf = _audio_toolbox()
        self._ref = None
        raw = os.fsencode(path)
        url = cf.CFURLCreateFromFileSystemRepresentation(None, raw, len(raw), False)
        if not url:
            raise RuntimeError(f"AudioToolbox can't address {path!r}")
        ref = ctypes.c_void_p()
        try:
            file_fmt = _ASBD(mSampleRate=sr, mFormatID=_fourcc("aach"), mChannelsPerFrame=1)
            _check(self._at.ExtAudioFileCreateWithURL(url, _fourcc("m4af"), ctypes.byref(file_fmt), None,
                                                      1, ctypes.byref(ref)),   # 1: kAudioFileFlags_EraseFile
                   "creating the file")
        finally:
            cf.CFRelease(url)
        self._ref = ref.value
        try:
            # 16-bit signed, packed, native (little) endian: what the chunk WAVs already hold.
            client = _ASBD(mSampleRate=sr, mFormatID=_fourcc("lpcm"), mFormatFlags=(1 << 2) | (1 << 3),
                           mBytesPerPacket=2, mFramesPerPacket=1, mBytesPerFrame=2, mChannelsPerFrame=1,
                           mBitsPerChannel=16)
            self._set(_fourcc("cfmt"), client, "setting the input format")
            conv = ctypes.c_void_p()                    # owned by the ExtAudioFile; not ours to dispose
            size = ctypes.c_uint32(ctypes.sizeof(conv))
            _check(self._at.ExtAudioFileGetProperty(self._ref, _fourcc("acnv"), ctypes.byref(size),
                                                    ctypes.byref(conv)), "finding the encoder")
            if not conv.value:
                raise RuntimeError("AudioToolbox has no encoder for HE-AAC")
            rate = ctypes.c_uint32(bitrate)
            _check(self._at.AudioConverterSetProperty(conv, _fourcc("brat"), ctypes.sizeof(rate),
                                                      ctypes.byref(rate)), "setting the bit rate")
            # A changed converter has to be pushed back into the file's format; NULL is enough.
            self._set(_fourcc("accf"), ctypes.c_void_p(), "applying the bit rate")
        except BaseException:
            self.abort()
            raise

    def _set(self, prop: int, value, doing: str) -> None:
        _check(self._at.ExtAudioFileSetProperty(self._ref, prop, ctypes.sizeof(value), ctypes.byref(value)), doing)

    def write(self, audio: np.ndarray) -> None:
        a = np.ascontiguousarray(audio, dtype=np.int16)
        if a.ndim != 1:
            raise ValueError("AACWriter takes mono audio")
        block = 1 << 20                                 # frames per call: keeps byte counts well inside UInt32
        for i in range(0, len(a), block):
            part = a[i:i + block]                       # a view; `a` keeps the memory alive for the call
            abl = _AudioBufferList(1, (_AudioBuffer * 1)(_AudioBuffer(1, part.nbytes, part.ctypes.data)))
            _check(self._at.ExtAudioFileWrite(self._ref, len(part), ctypes.byref(abl)), "encoding")

    def close(self) -> None:
        """Flush the encoder and finish the file; disposing is what writes the m4a's index."""
        ref, self._ref = self._ref, None
        if ref:
            _check(self._at.ExtAudioFileDispose(ref), "finishing the file")

    def abort(self) -> None:
        ref, self._ref = self._ref, None
        if ref:
            self._at.ExtAudioFileDispose(ref)          # the file is being thrown away; its status doesn't matter


_aac_ok: bool | None = None
_aac_lock = threading.Lock()


def aac_available() -> bool:
    """Whether this Mac's HE-AAC encoder works: tried once, on a few milliseconds of silence."""
    global _aac_ok
    with _aac_lock:
        if _aac_ok is None:
            d = tempfile.mkdtemp(prefix="narrate-aac-")
            try:
                w = AACWriter(os.path.join(d, "probe.m4a"))
                try:
                    w.write(np.zeros(4096, np.int16))
                    w.close()
                finally:
                    w.abort()
                _aac_ok = True
            except Exception as e:  # noqa: BLE001 — any failure means "not on this Mac"
                print(f"HE-AAC encoder unavailable: {e}", file=sys.stderr)
                _aac_ok = False
            finally:
                shutil.rmtree(d, ignore_errors=True)
        return _aac_ok


def _remove(path: str) -> None:
    try:
        os.remove(path)
    except OSError:
        pass


def encode_chunks(paths: list[str], path: str, fmt: str, sr: int = SAMPLE_RATE,
                  should_stop: Callable[[], bool] = lambda: False,
                  progress: Callable[[int], None] | None = None) -> tuple[str, int]:
    """Concatenate the chunk WAVs in `paths`, in order, into one file at `path` (extension chosen by
    fmt: m4a is HE-AAC from AudioToolbox, or MP3 if that encoder won't open). Chunks are streamed
    from disk one at a time, so an eight-hour book costs one chunk of memory. The file is written
    under a hidden temporary name and only renamed into place once it's complete; on cancel
    (`should_stop`, checked between chunks → InterruptedError) or any failure, the encoder is
    stopped and the partial file removed. Returns (final path, total frames)."""
    # out_base normally has no extension, and a stem like "Smith et al. 2019 – Fenrir" must keep
    # everything after its dots, so only strip a real audio extension.
    base, dot_ext = os.path.splitext(path)
    if dot_ext.lower() not in (".mp3", ".m4a", ".wav"):
        base = path
    folder, stem = os.path.split(base)
    partial = lambda ext: os.path.join(folder, "." + stem + ".partial" + ext)  # noqa: E731
    aac = None
    if fmt == "m4a":
        # A folder we can't write to is an error in its own right, not a reason to switch codecs.
        open(partial(".m4a"), "wb").close()
        try:
            aac = AACWriter(partial(".m4a"), sr)
        except Exception as e:  # noqa: BLE001 — MP3 still gets the book written
            print(f"HE-AAC encoder unavailable, writing MP3 instead: {e}", file=sys.stderr)
            _remove(partial(".m4a"))
    ff = None if aac else ffmpeg()
    ext = ".wav" if fmt == "wav" else ".m4a" if aac else ".mp3"
    out = base + ext
    tmp = partial(ext)
    proc = snd = None
    frames = 0
    try:
        if aac:
            write = aac.write
        elif ext == ".mp3" and ff:
            # ffmpeg's own errors go to our stderr (the app's log); a pipe nobody reads could fill and stall it.
            proc = subprocess.Popen([ff, "-y", "-loglevel", "error", "-f", "s16le", "-ar", str(sr), "-ac", "1",
                                     "-i", "pipe:0", "-c:a", "libmp3lame", "-q:a", "2", tmp], stdin=subprocess.PIPE)
            write = lambda a: proc.stdin.write(a.tobytes())  # noqa: E731
        else:
            snd = (sf.SoundFile(tmp, "w", sr, 1, "PCM_16", format="WAV") if ext == ".wav" else
                   sf.SoundFile(tmp, "w", sr, 1, format="MP3", bitrate_mode="VARIABLE", compression_level=0.25))
            write = snd.write
        if not paths:
            write(np.zeros(sr // 2, np.int16)); frames = sr // 2
        for i, p in enumerate(paths):
            if should_stop():
                raise InterruptedError
            audio, chunk_sr = sf.read(p, dtype="int16")
            if chunk_sr != sr or audio.ndim != 1:
                raise RuntimeError(f"{os.path.basename(p)} isn't {sr} Hz mono")
            write(audio)
            frames += len(audio)
            if progress:
                progress(i + 1)
        if aac:
            aac.close()
        elif proc:
            proc.stdin.close()
            if proc.wait():
                raise RuntimeError(f"ffmpeg failed while encoding (exit {proc.returncode})")
        else:
            snd.close()
        os.replace(tmp, out)
    except BaseException as e:
        if aac:
            aac.abort()
        if proc:
            proc.kill(); proc.wait()
            try:
                proc.stdin.close()
            except OSError:
                pass
        if snd:
            snd.close()
        _remove(tmp)
        if isinstance(e, BrokenPipeError) and proc:  # ffmpeg died mid-stream; it said why on stderr
            raise RuntimeError(f"ffmpeg failed while encoding (exit {proc.returncode})") from e
        raise
    return out, frames


def wav_bytes(audio: np.ndarray, sr: int = SAMPLE_RATE) -> bytes:
    import io
    buf = io.BytesIO()
    sf.write(buf, audio, sr, format="WAV", subtype="PCM_16")
    return buf.getvalue()
