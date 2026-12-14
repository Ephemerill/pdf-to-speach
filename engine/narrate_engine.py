"""Narrate engine — the Python half of the Mac app.

The Swift app launches this as a subprocess and talks JSON lines over stdin/stdout:

    → {"id": 1, "op": "extract", "path": "/x.pdf"}
    ← {"id": 1, "event": "progress", ...}          (zero or more, for long jobs)
    ← {"id": 1, "result": {...}}  |  {"id": 1, "error": "message"}

Ops: hello, warm_up, extract, sample, say, narrate, cancel, prioritize. Jobs run one at a time
on a worker thread so `cancel` / `prioritize` can be read while a narration is in flight.

`narrate` streams: it emits a `plan` event (the chunk list), then one `chunk` event per synthesized
(or cached) chunk (a WAV file the app can play immediately) in whatever order the app asked for via
`prioritize`, then encodes the chunks into one file (fmt m4a | mp3 | wav), writes its `.narrate.json`
read-along sidecar next to it (with the request's speed, and its `info` object copied verbatim for
the app's library), and returns {path, duration, sidecar}.
"""
from __future__ import annotations

import hashlib
import json
import os
import queue
import re
import sys
import threading
import traceback

# onnxruntime's official Mac builds report usage to Microsoft unless told not to, and nothing leaves
# this Mac. It has to be set before the library is imported.
os.environ["ORT_DISABLE_TELEMETRY"] = "1"

import numpy as np
import soundfile as sf

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from narrate import pronounce  # noqa: E402
from narrate import epub_text, formats, pdf_text, tts  # noqa: E402

# The protocol owns the real stdout. Everything else (our prints, onnxruntime / phonemizer
# chatter at the C level) is routed to stderr so it can never corrupt a JSON line.
_proto = os.fdopen(os.dup(1), "w", encoding="utf-8", buffering=1)
os.dup2(2, 1)
sys.stdout = sys.stderr
_out_lock = threading.Lock()


def send(msg: dict) -> None:
    with _out_lock:
        try:
            _proto.write(json.dumps(msg, ensure_ascii=False) + "\n")
            _proto.flush()
        except (OSError, ValueError):
            pass        # the app is gone; raising here would kill the thread. The stdin loop sees it and exits.


# -- chunk cache ------------------------------------------------------------
# The app keeps one chunk folder per voice+speed, so narrating a book again (switching back to a
# voice, re-generating after a crash) only synthesizes chunks that aren't already there. Each chunk
# is chunk-NNNNN.wav plus chunk-NNNNN.json naming what it holds; the JSON is written last, so a
# chunk without one (interrupted, or a silent stand-in for a failure) is simply made again.

def _chunk_path(chunk_dir: str, k: int) -> str:
    return os.path.join(chunk_dir, f"chunk-{k:05d}.wav")


def _chunk_key(voice: str, speed: float, plan: list[dict], k: int, pron: str = "") -> str:
    # The leading pause is baked into the audio, and it depends on the chunk before. `pron` names the
    # pronunciation rules and the user's list entries that touch this chunk, so editing an entry
    # re-makes only the chunks that contain that word.
    return hashlib.sha1(f"{voice}|{speed}|{tts.chunk_pause(plan, k)}|{pron}|{plan[k]['text']}".encode()).hexdigest()


def _write_json(path: str, obj) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, separators=(",", ":"))
    os.replace(tmp, path)


def _load_chunk(chunk_dir: str, k: int, key: str, n_words: int, sr: int):
    """(frames, timings) of a cached chunk k made from the same text, voice and speed, else None."""
    wav = _chunk_path(chunk_dir, k)
    try:
        with open(wav[:-4] + ".json", encoding="utf-8") as f:
            meta = json.load(f)
        if meta.get("key") != key or len(meta["words"]) != n_words:
            return None
        info = sf.info(wav)
        if info.samplerate != sr or abs(info.frames / sr - meta["duration"]) > 0.01:
            return None                                 # truncated or replaced behind our back
        return info.frames, meta["words"]
    except Exception:  # noqa: BLE001 — missing or unreadable: synthesize it again
        return None


def _store_chunk(chunk_dir: str, k: int, key: str | None, audio, words, sr: int) -> tuple[int, list]:
    wav = _chunk_path(chunk_dir, k)
    meta = wav[:-4] + ".json"
    try:
        os.remove(meta)                                 # never let an old key vouch for new audio
    except FileNotFoundError:
        pass
    tmp = wav + ".tmp"
    sf.write(tmp, audio, sr, format="WAV", subtype="PCM_16")
    os.replace(tmp, wav)
    timings = [[w.start, w.end] for w in words]
    if key:
        _write_json(meta, {"key": key, "duration": round(len(audio) / sr, 3), "words": timings})
    return len(audio), timings


class Engine:
    def __init__(self) -> None:
        self.tts = tts.Engine()
        self.jobs: queue.Queue = queue.Queue()
        self.cancel = threading.Event()
        self.current_id: int | None = None
        self.cancelled: set = set()   # ids cancelled before their turn came
        self.priority = 0        # chunk index the listener wants next (see op_narrate)
        self.last_failure = ""   # why the last chunk failed to synthesize, for the give-up message
        self.worker = threading.Thread(target=self._worker, daemon=True)
        self.worker.start()

    # -- job plumbing -------------------------------------------------------
    def _worker(self) -> None:
        while True:
            req = self.jobs.get()
            if req is None:               # stdin closed: finish up and exit
                self.jobs.task_done()
                return
            rid = req.get("id")
            if rid in self.cancelled:          # cancelled while still queued
                self.cancelled.discard(rid)
                send({"id": rid, "error": "cancelled", "cancelled": True})
                self.jobs.task_done()
                continue
            self.current_id = rid
            self.cancel.clear()
            try:
                result = getattr(self, "op_" + req["op"])(req)
                send({"id": rid, "result": result if result is not None else {}})
            except InterruptedError:
                send({"id": rid, "error": "cancelled", "cancelled": True})
            except Exception as e:  # noqa: BLE001
                traceback.print_exc()
                send({"id": rid, "error": str(e) or e.__class__.__name__})
            finally:
                self.current_id = None
                self.jobs.task_done()

    def progress(self, rid, **payload) -> None:
        send({"id": rid, "event": "progress", **payload})

    # -- ops ----------------------------------------------------------------
    def op_hello(self, req):
        # sample_key changes whenever the sample script does, so the app can drop stale cached previews.
        # aac: whether this Mac's HE-AAC encoder works, i.e. whether fmt "m4a" really gives an .m4a.
        return {"version": 3, "ffmpeg": bool(tts.ffmpeg()), "aac": tts.aac_available(),
                "model_ready": tts.model_ready(),
                "voices": [v.__dict__ for v in tts.VOICES],
                "sample_key": hashlib.sha1((tts.SAMPLE_TEXT + pronounce.VERSION).encode()).hexdigest()[:10]}

    def op_warm_up(self, req):
        self.tts.warm_up()
        return {"ready": True}

    def op_extract(self, req):
        """A PDF, an EPUB (zipped or an unpacked folder), or any other file MuPDF can lay out (see
        `formats`). Everything but a PDF is laid out into pages once and the layout kept as a PDF in
        `cache_dir` (the reply's `pdf`), which the app shows and copies pages from as it would a
        PDF's; the reply's `path` stays the file that was opened.

        The app lays out Office documents, RTF and web pages itself and passes that PDF as
        `rendition` (with `slides` for a presentation, where small print isn't footnotes)."""
        rid = req["id"]
        # A label, and for the page-by-page passes how far along they are (done/total), which the
        # app draws as the orb's filling arc.
        progress = lambda label, **counts: self.progress(rid, label=label, **counts)   # noqa: E731
        path = req["path"]
        cache = req.get("cache_dir") or os.path.join(os.path.expanduser("~/Library/Caches"), "Narrate", "Books")
        extra = {"format": "pdf"}
        if req.get("rendition"):
            slides = bool(req.get("slides"))
            furniture = {"Spreadsheet": "none", "Word": "notes", "Document": "notes",
                         "Web Page": "notes"}.get(req.get("format"), "print")
            doc = pdf_text.extract(req["rendition"], progress=progress, slides=slides, furniture=furniture)
            doc.name, doc.path = os.path.basename(path.rstrip("/")), path
            extra = {"format": req.get("format") or "document", "pdf": req["rendition"]}
        elif epub_text.is_epub(path):
            r = epub_text.extract(path, cache, progress=progress)
            doc = r.document
            extra = {"format": "epub", "pdf": r.rendition, "title": r.title}
        elif formats.kind(path) and not path.lower().endswith(".pdf"):
            pdf = formats.rendition(path, cache, progress=progress)
            doc = pdf_text.extract(pdf, progress=progress, furniture=formats.furniture(path))
            doc.name, doc.path = os.path.basename(path), path
            extra = {"format": formats.kind(path), "pdf": pdf}
        else:
            doc = pdf_text.extract(path, req.get("first"), req.get("last"), progress=progress)
        return {"name": doc.name, "path": doc.path, "pages": doc.pages, "page_blocks": doc.page_blocks,
                "page_blocks_all": doc.page_blocks_all, "scanned_pages": doc.scanned_pages,
                "outline": [s.__dict__ for s in doc.outline], "outline_source": doc.outline_source, **extra}

    def op_sample(self, req):
        audio = self.tts.sample(req["voice"], float(req.get("speed", 1.0)))
        with open(req["out"], "wb") as f:
            f.write(tts.wav_bytes(audio, self.tts.sample_rate))
        return {"path": req["out"]}

    def op_say(self, req):
        """Speak `text` (a pronunciation-list preview). `entries`, when given, is the list to use instead
        of the saved one, so an entry can be heard before it's saved; `packs` then says which word packs
        apply. Returns the WAV path and the phonemes spoken, in IPA."""
        voice = req.get("voice") or "am_fenrir"
        lexicon = None
        if req.get("entries") is not None:
            lexicon = pronounce.Lexicon(None)
            lexicon.set_entries(req["entries"], self.tts.g2p(voice))
            lexicon.packs = set(req.get("packs", []))
        text = " ".join(str(req["text"]).split())
        audio = self.tts.synth(text, voice, float(req.get("speed", 1.0)), lexicon)
        with open(req["out"], "wb") as f:
            f.write(tts.wav_bytes(audio, self.tts.sample_rate))
        ps = self.tts.phonemes(text.split(), voice, lexicon)
        return {"path": req["out"], "phonemes": pronounce.misaki_to_ipa(" ".join(p for p in ps if p))}

    def op_narrate(self, req):
        rid = req["id"]
        paragraphs = [re.sub(r"\s+", " ", p).strip() for p in req["paragraphs"]]
        paragraphs = [p for p in paragraphs if p]
        voice, speed = req["voice"], float(req.get("speed", 1.0))
        chunk_dir = req["chunk_dir"]
        os.makedirs(chunk_dir, exist_ok=True)

        plan = self.tts.plan(paragraphs, tts.MAX_CHUNK)
        n = len(plan)
        send({"id": rid, "event": "plan",
              "chunks": [{k: v for k, v in c.items() if k != "text"} for c in plan]})
        # A voice switched mid-book starts where the listener is (`start_word`, in reading order),
        # not at the top.
        self.priority = 0
        word = int(req.get("start_word", 0))
        first_word = np.cumsum([0] + [len(p.split()) for p in paragraphs])
        for c in plan:
            if first_word[c["paragraph"]] + c["word_offset"] <= word:
                self.priority = c["index"]
        backend = self.tts
        sr = backend.sample_rate

        def pron(k):
            return backend.pronunciation_key(plan[k]["text"])

        backend.should_stop = self.cancel.is_set
        batch = getattr(backend, "first_batch", 1)
        pending = set(range(n))
        # Only timings are kept here, never audio: the chunk WAVs on disk are the audio, so memory
        # doesn't grow with the length of the book.
        done: dict[int, tuple[int, list]] = {}       # k -> (frames, [[start, end], ...])
        step = max(1, n // 100)
        # Failures in a row, counting only neighbouring chunks: stand-ins aren't cached, so a re-run
        # synthesizes just those, back to back, and isolated ones mustn't add up to a "global" failure.
        failures, last_failed = 0, -2
        seen = None
        prio = j = 0

        def finish(k, frames, timings, cached):
            done[k] = (frames, timings)
            pending.discard(k)
            send({"id": rid, "event": "chunk", "index": k, "path": _chunk_path(chunk_dir, k),
                  "duration": round(frames / sr, 3), "words": timings, "cached": cached})
            # A cached run can deliver a whole book in a second; ~1% steps are plenty for the bar then.
            if not cached or len(done) % step == 0 or len(done) == n:
                self.progress(rid, done=len(done), total=n)

        while pending:
            if self.cancel.is_set():
                raise InterruptedError
            # Serve the chunk the listener skipped to (and onwards) first, then go back for the gaps.
            # Positions count from `prio`, wrapping; everything before position j is done, so finding
            # the next chunks doesn't re-sort everything pending for every chunk of a long book.
            want = self.priority
            if want != seen:
                seen, prio, j = want, min(max(0, int(want)), n - 1), 0
            ks, i = [], j
            while len(ks) < batch and i < n:
                k = (prio + i) % n
                if k in pending:
                    if not ks:
                        j = i
                    ks.append(k)
                i += 1
            batch = getattr(backend, "batch_size", 1)

            todo = []
            for k in ks:
                hit = _load_chunk(chunk_dir, k, _chunk_key(voice, speed, plan, k, pron(k)), plan[k]["words"], sr)
                if hit:
                    finish(k, *hit, cached=True)
                else:
                    todo.append(k)
            for k, (audio, words), ok in self._synth(backend, plan, todo, voice, speed):
                if ok:
                    failures = 0
                else:
                    failures = failures + 1 if k == last_failed + 1 else 1
                    last_failed = k
                if failures >= 5:
                    raise RuntimeError(f"Speech synthesis keeps failing ({self.last_failure})")
                key = _chunk_key(voice, speed, plan, k, pron(k)) if ok else None   # a stand-in is retried next run
                finish(k, *_store_chunk(chunk_dir, k, key, audio, words, sr), cached=False)
        if self.cancel.is_set():
            raise InterruptedError

        self.progress(rid, label="Encoding…", done=0, total=n)
        out, frames = tts.encode_chunks(
            [_chunk_path(chunk_dir, k) for k in range(n)], req["out_base"], req.get("fmt", "mp3"), sr,
            should_stop=self.cancel.is_set,
            progress=lambda k: (k % step == 0 or k == n) and self.progress(rid, label="Encoding…", done=k, total=n))

        # The read-along sidecar is written here rather than returned: for a long book it's megabytes
        # of JSON, which the app would otherwise have to parse off one protocol line.
        out_words: list[list] = [[] for _ in paragraphs]
        offset = 0
        for k, c in enumerate(plan):
            chunk_frames, timings = done[k]
            t0 = offset / sr
            out_words[c["paragraph"]] += [[w, round(t0 + a, 3), round(t0 + b, 3)]
                                          for w, (a, b) in zip(c["text"].split(), timings)]
            offset += chunk_frames
        duration = round(frames / sr, 2)
        voice_name = req.get("voice_name") or (tts.VOICE_BY_ID[voice].name if voice in tts.VOICE_BY_ID else voice)
        sidecar = os.path.splitext(out)[0] + ".narrate.json"
        meta = {"path": out, "name": os.path.basename(out),
                "title": req.get("title") or os.path.splitext(os.path.basename(out))[0],
                "voice": voice_name, "duration": duration, "paragraphs": out_words, "voiceID": voice,
                "speed": speed}
        if req.get("info") is not None:
            meta["info"] = req["info"]                  # the app's (pages, source, created), kept for its library
        _write_json(sidecar, meta)
        return {"path": out, "duration": duration, "sidecar": sidecar}

    def _synth(self, backend, plan, ks, voice, speed):
        """Yield (k, (audio, words), ok) for each chunk in ks. A chunk that fails is logged and replaced
        by silence (ok=False) so one odd sentence can't sink an eight-hour book."""
        if not ks:
            return
        backend.warm_up()              # a model that can't load fails the job here, not chunk by chunk
        if len(ks) > 1:
            try:
                results = tts.synth_chunks(backend, plan, ks, voice, speed)
            except InterruptedError:
                raise
            except Exception:  # noqa: BLE001 — retried one by one below, to find the culprit
                results = None
            if results is not None:
                yield from ((k, r, True) for k, r in zip(ks, results))
                return
        for k in ks:
            if self.cancel.is_set():
                raise InterruptedError
            try:
                result = tts.synth_chunk(backend, plan, k, voice, speed)
            except InterruptedError:
                raise
            except Exception as e:  # noqa: BLE001
                self.last_failure = str(e) or e.__class__.__name__
                print(f"chunk {k} failed, using silence: {plan[k]['text'][:80]!r}", file=sys.stderr)
                traceback.print_exc()
                yield k, tts.silent_chunk(backend, plan, k), False
            else:
                yield k, result, True

    def _side(self, req) -> None:
        try:
            send({"id": req.get("id"), "result": getattr(self, "op_" + req["op"])(req)})
        except Exception as e:  # noqa: BLE001
            traceback.print_exc()
            send({"id": req.get("id"), "error": str(e) or e.__class__.__name__})

    # -- stdin loop ---------------------------------------------------------
    def serve(self) -> None:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError:
                continue
            op = req.get("op")
            if op == "cancel":
                target = req.get("target")
                if self.current_id is not None and target in (None, self.current_id):
                    self.cancel.set()
                elif target is not None:
                    self.cancelled.add(target)
                send({"id": req.get("id"), "result": {}})
            elif op == "prioritize":
                self.priority = int(req.get("chunk", 0))
                send({"id": req.get("id"), "result": {}})
            elif op == "power":
                # The app's low-power setting: takes effect from the next chunk, even mid-book.
                self.tts.low_power = bool(req.get("low"))
                send({"id": req.get("id"), "result": {}})
            elif op == "say":
                # Previews run beside the job queue, so a word can be tried while a book is generating.
                threading.Thread(target=self._side, args=(req,), daemon=True).start()
            elif op == "hello":
                # Answer immediately (not queued) so the app can show state before the model loads.
                send({"id": req.get("id"), "result": self.op_hello(req)})
            elif hasattr(self, "op_" + str(op)):
                self.jobs.put(req)
            else:
                send({"id": req.get("id"), "error": f"unknown op {op!r}"})
        # stdin closed: the app quit (or died). Don't finish a job nobody will receive.
        self.cancel.set()
        while not self.jobs.empty():
            try:
                self.jobs.get_nowait(); self.jobs.task_done()
            except queue.Empty:
                break
        self.jobs.put(None)
        # A job deep in one long step may not notice the cancel. Don't linger for it: every file it
        # writes appears whole or not at all.
        self.worker.join(timeout=5)
        if self.worker.is_alive():
            os._exit(0)


if __name__ == "__main__":
    Engine().serve()
