"""Pronunciation: turning the words of a chunk into the phonemes Kokoro speaks.

Four layers, applied word by word so every phoneme can be traced back to the text word it came from
(the read-along highlights rely on that):

1. The user's pronunciation list (`Lexicon`): "YHWH" sounds like "YAH-way". Entries are respellings
   (syllables split by hyphens, the stressed one in CAPITALS), plain English sound-alikes ("Yahweh"),
   or raw phonemes between slashes ("/jˈɑwA/").
2. Word packs (`Pack`), switched on by the user: "Biblical & theology" says thousands of names and
   terms (packs/biblical.tsv). The user's own list always wins over a pack.
3. Scholarly shorthand (`normalize`): "pp. 12–15" → "pages 12 to 15", "Henry VIII" → "Henry the
   Eighth", "Deut 20:16–18" → "Deuteronomy 20, verses 16 to 18", "e.g." → "for example", and
   transliterations ("ḥerem", "ʾĕlōhîm") stripped of the marks English can't read.
4. Grapheme-to-phoneme (`G2P`): misaki, the converter Kokoro was trained on — a big pronunciation
   dictionary, part-of-speech tagging for words like "read" and "lead", espeak-ng for words it
   doesn't know. When misaki can't be loaded, espeak-ng alone, as before.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import threading
import unicodedata

# Bump when normalize / respell / the G2P change what is spoken, so cached audio is made again.
VERSION = "misaki-2"

# ------------------------------------------------------------------ user list

class Lexicon:
    """The user's pronunciation list, kept in a JSON file the app writes:
    {"entries": [{"word": "YHWH", "sounds_like": "YAH-way"}, ...]}. Reloaded whenever the file changes."""

    def __init__(self, path: str | None) -> None:
        self.path = path
        self._mtime = None
        self._lock = threading.Lock()
        self.entries: list[dict] = []
        self.packs: set[str] = set()                    # word packs switched on in the same file
        # first word (folded) -> [(words tuple, phonemes, entry signature)], longest phrases first
        self._index: dict[str, list[tuple[tuple[str, ...], str, str]]] = {}

    def refresh(self, g2p: "G2P") -> None:
        with self._lock:
            try:
                mtime = os.path.getmtime(self.path) if self.path else None
            except OSError:
                mtime = None
            if mtime == self._mtime:
                return
            self._mtime = mtime
            data = {}
            if mtime is not None:
                try:
                    with open(self.path, encoding="utf-8") as f:
                        data = json.load(f)
                except (OSError, ValueError):
                    data = {}
            self.packs = set(data.get("packs", []))
            self.set_entries(data.get("entries", []), g2p)

    def set_entries(self, entries: list[dict], g2p: "G2P") -> None:
        self.entries = [e for e in entries if str(e.get("word", "")).strip() and str(e.get("sounds_like", "")).strip()]
        index: dict[str, list] = {}
        for e in self.entries:
            words = tuple(fold(w) for w in str(e["word"]).split())
            ps = respell(str(e["sounds_like"]), g2p)
            if not words or not ps:
                continue
            sig = hashlib.sha1(f"{e['word']}|{e['sounds_like']}".encode()).hexdigest()[:8]
            index.setdefault(words[0], []).append((words, ps, sig, words))
        for v in index.values():
            v.sort(key=lambda x: -len(x[0]))
        self._index = index

    def match(self, cores: list[str], i: int) -> tuple[int, str, str] | None:
        """(number of words matched, phonemes, signature) for an entry starting at word i.
        A possessive or plural ending on the last word ("YHWH's", "Canaanites") is added on."""
        first = self._key(cores[i])
        keys = [(first, "")] + _suffix_forms(first)
        for key, suffix in keys:
            for words, ps, sig, written in self._ranked(self._index.get(key, ()), cores, i):
                n = len(words)
                if i + n > len(cores) or (n > 1 and suffix) or not self._accepts(written, cores[i:i + n]):
                    continue
                if n == 1:
                    if suffix and not self._takes(written[-1], suffix):
                        continue
                    return 1, _add_ending(ps, suffix), sig
                got = [self._key(c) for c in cores[i:i + n]]
                if got[:-1] != list(words[:-1]):
                    continue
                if got[-1] == words[-1]:
                    return n, ps, sig
                for b, suf in _suffix_forms(got[-1]):
                    if b == words[-1] and self._takes(written[-1], suf):
                        return n, _add_ending(ps, suf), sig
        return None

    # How words are compared; a word pack is stricter.
    def _key(self, word: str) -> str:
        return fold(word)

    def _takes(self, written: str, suffix: str) -> bool:
        return True

    def _accepts(self, written: tuple[str, ...], cores: list[str]) -> bool:
        return True

    def _ranked(self, candidates, cores: list[str], i: int):
        return candidates

    def signature(self, text: str) -> str:
        """What in the list could change how `text` is spoken: the entries whose first word appears in it."""
        low = fold(text)
        sigs = sorted(sig for key, cands in self._index.items() if key in low for _, _, sig, _ in cands)
        return ",".join(sigs)


class Pack(Lexicon):
    """A word pack shipped with the app: "word<TAB>respelling" lines in the strict notation of
    `pack_phonemes`. A respelling of "=" lists a word the voice already says properly (it is read the
    normal way, and no foreign term spelled like it can take its place). Loaded on first use. A capitalized entry ("Job") only matches a capitalized
    word, so it never catches the ordinary one ("job")."""

    def __init__(self, path: str) -> None:
        super().__init__(None)
        self.source = path
        self._loaded = False

    def load(self) -> "Pack":
        with self._lock:
            if self._loaded:
                return self
            index: dict[str, list] = {}
            try:
                with open(self.source, encoding="utf-8") as f:
                    lines = f.read().splitlines()
            except OSError:
                lines = []
            for line in lines:
                word, _, say = line.partition("\t")
                written = tuple(word.split())
                ps = pack_phonemes(say) if say and not line.startswith("#") else None
                if not written or ps is None or len(ps.split()) != len(written):
                    continue
                words = tuple(self._key(w) for w in written)
                sig = hashlib.sha1(line.encode()).hexdigest()[:8]
                index.setdefault(words[0], []).append((words, ps, sig, written))
            for v in index.values():                       # longest first, names before common words
                v.sort(key=lambda x: (-len(x[0]), x[3] == tuple(w.lower() for w in x[3])))
            self._index = index
            self._loaded = True
        return self

    def _key(self, word: str) -> str:
        return fold(_strip_marks(word))

    def _takes(self, written: str, suffix: str) -> bool:
        # Not lowercase terms either: their plural spellings can be English words ("arche" → "arches").
        if suffix in ("'s", "s'", "'"):
            return True
        # Peoples and parties ("Amorite", "Nestorian", "Pharisee"), not "Pilate" + s = "Pilates".
        return written[:1].isupper() and written.lower().endswith(("ite", "ian", "ean", "ist", "see", "cee"))

    def _ranked(self, candidates, cores: list[str], i: int):
        if len(candidates) < 2:
            return candidates
        # Longest first, then the row spelled exactly like the text ("agapē" over "agape").
        return sorted(candidates, key=lambda x: (-len(x[0]), tuple(cores[i:i + len(x[0])]) != x[3]))

    def _accepts(self, written: tuple[str, ...], cores: list[str]) -> bool:
        for w, c in zip(written, cores):
            if _strip_marks(w) != w and _strip_marks(c) == c:   # "ʾādām" mustn't answer to "Adam"
                return False
            if len(w) > 1 and w.isupper():                     # "LXX": only written like that
                if not c.startswith(w):
                    return False
            else:
                head = next((ch for ch in w if ch.isalpha()), "")
                got = next((ch for ch in _strip_marks(c) if ch.isalpha()), "")
                if head.isupper() and not got.isupper():
                    return False
        return True

    def signature(self, text: str) -> str:
        """Empty unless the pack changes how `text` is read (its words, footnote and verse numbers,
        chapter starts); then a digest of the changed reading, for cache keys."""
        pieces = _pieces(text.split())[0]
        with_pack = normalize(pieces, None, self)
        if with_pack == normalize(pieces, None, None):
            return ""
        return hashlib.sha1(repr(with_pack).encode()).hexdigest()[:10]


def fold(s: str) -> str:
    """Case- and apostrophe-insensitive form used for matching list entries."""
    return s.casefold().replace("’", "'").replace("ʼ", "'")


def _add_ending(ps: str, suffix: str) -> str:
    """`ps` with the sound of a plural/possessive ending (not after a word the entry leaves alone)."""
    return ps if ps.endswith(KEEP) else ps + _suffix_phonemes(ps, suffix)


def _suffix_forms(w: str) -> list[tuple[str, str]]:
    """(base, ending) readings of a possessive or plural word: "canaanites" → ("canaanite", "s"), …"""
    return [(w[: -len(suf)], suf) for suf in ("'s", "s'", "es", "s", "'")
            if w.endswith(suf) and len(w) > len(suf) + 1]


def _suffix_phonemes(ps: str, suffix: str) -> str:
    """The sound a plural/possessive ending adds after phonemes `ps`."""
    if suffix in ("", "'"):
        return ""
    last = ps.rstrip("ˈˌ ")[-1:] if ps else ""
    if last in "szʃʒʧʤ":
        return "ɪz"
    if suffix == "es":
        return "ɪz" if last in "szʃʒʧʤ" else "z"
    return "s" if last in "ptkfθ" else "z"


# ------------------------------------------------------------------ respelling

# Respelling graphemes, longest first. Values are misaki phonemes (A=eɪ, I=aɪ, O=oʊ, W=aʊ, Y=ɔɪ).
_GRAPHEMES = [
    ("tch", "ʧ"), ("eye", "I"), ("igh", "I"), ("air", "ɛɹ"), ("are", "ɛɹ"), ("ear", "ɪɹ"),
    ("eer", "ɪɹ"), ("ier", "ɪɹ"), ("ore", "ɔɹ"), ("our", "ʊɹ"),
    ("ar", "ɑɹ"), ("or", "ɔɹ"), ("ur", "ɜɹ"), ("er", "ɜɹ"), ("ir", "ɜɹ"),
    ("ah", "ɑ"), ("aw", "ɔ"), ("ay", "A"), ("ai", "A"), ("ee", "i"), ("ea", "i"),
    ("eh", "ɛ"), ("ih", "ɪ"), ("oh", "O"), ("oa", "O"), ("oo", "u"), ("ou", "W"), ("ow", "W"),
    ("oy", "Y"), ("oi", "Y"), ("uh", "ʌ"), ("uu", "ʊ"), ("ew", "ju"),
    ("ch", "ʧ"), ("sh", "ʃ"), ("zh", "ʒ"), ("th", "θ"), ("dh", "ð"), ("ng", "ŋ"), ("kh", "x"),
    ("ph", "f"), ("ck", "k"), ("qu", "kw"), ("ts", "ts"),
    ("b", "b"), ("d", "d"), ("f", "f"), ("g", "ɡ"), ("h", "h"), ("j", "ʤ"), ("k", "k"), ("l", "l"),
    ("m", "m"), ("n", "n"), ("p", "p"), ("q", "k"), ("r", "ɹ"), ("s", "s"), ("t", "t"), ("v", "v"),
    ("w", "w"), ("x", "ks"), ("z", "z"),
]
_SHORT = {"a": "æ", "e": "ɛ", "i": "ɪ", "o": "ɑ", "u": "ʌ"}
_OPEN = {"a": "ɑ", "e": "ɛ", "i": "i", "o": "O", "u": "u"}         # a vowel ending its syllable
_LONG = {"a": "A", "e": "i", "i": "I", "o": "O", "u": "u"}          # vowel-consonant-e ("kwine")
_VOWELS = set("aeiouy")


def _syllable(syl: str, stressed: bool) -> str:
    s = syl.lower()
    out: list[str] = []
    m = re.fullmatch(r"([^aeiouy]*)([aeiou])([bcdfgjklmnpstvz]{1,2})e", s)
    if m:                                               # magic e: "kwine" → kwIn, "tome" → tOm
        return _syllable(m.group(1), stressed) + _LONG[m.group(2)] + _syllable(m.group(3), stressed)
    i = 0
    while i < len(s):
        c = s[i]
        if not c.isalpha():
            i += 1
            continue
        for g, p in _GRAPHEMES:
            if s.startswith(g, i):
                if not stressed and p == "ɜɹ":
                    p = "əɹ"
                elif not stressed and p == "ʌ":
                    p = "ə"
                out.append(p)
                i += len(g)
                break
        else:
            rest = s[i + 1:]
            if c == "c":                                # soft before e/i/y, else hard
                out.append("s" if rest[:1] in ("e", "i", "y") else "k")
            elif c == "y":
                if out and rest == "e":
                    out.append("I")                     # "NYE", "bye"
                    i += 1
                elif not out or (rest[:1] in _VOWELS):
                    out.append("j")                     # "yah"
                elif not any(ch in _VOWELS for ch in rest):
                    out.append("I")                     # "kwy", "my"
                else:
                    out.append("ɪ")
            elif c in _SHORT:
                ends = not any(ch.isalpha() for ch in rest)
                if len(s) == 1 and not stressed and c in "au":
                    out.append("ə")                     # "a-MEN"
                elif ends and len(s) > 1:
                    out.append(_OPEN[c])                # "YO", "ki", "pa"
                elif not stressed and c == "u":
                    out.append("ə")                     # "nus" in "uh-KWY-nus"
                else:
                    out.append(_SHORT[c])
            i += 1
    return "".join(out)


_BARE_VOWEL_END = re.compile(r"(?:^|[^aeiouy])[aeiou]$|[^e]ye$")


def respell(sounds_like: str, g2p: "G2P | None" = None) -> str:
    """Phonemes for what the user typed in "sounds like".

    - "/…/": phonemes as written (IPA diphthongs are folded to misaki's letters).
    - with hyphens: a respelling, one syllable per piece, CAPITALS for stress ("uh-KWY-nus").
    - otherwise: read as ordinary English words ("Yahweh", "ah key nus")."""
    s = sounds_like.strip()
    if not s:
        return ""
    if s.startswith("/") or s.startswith("["):
        return ipa_to_misaki(s.strip("/[] "))
    # The word packs' notation (what "Change Pronunciation…" fills in) converts exactly, as long as no
    # syllable ends in a bare vowel ("YO", "nye"), where the looser reading below differs.
    syllables = re.split(r"[\s-]+", s)
    if (any(x.isupper() for x in syllables) and not any(_BARE_VOWEL_END.search(x.lower()) for x in syllables)
            and (exact := pack_phonemes(s))):
        return exact
    if "-" not in s and g2p is not None:
        return " ".join(p for p in (g2p.phonemize_word(w) for w in s.split()) if p)
    words = []
    for word in s.split():
        syls = [x for x in word.split("-") if any(ch.isalpha() for ch in x)]
        if not syls:
            continue
        marked = [x.isupper() and sum(ch.isalpha() for ch in x) >= 1 and x != x.lower() for x in syls]
        if all(marked) and len(syls) > 1:
            marked = [False] * len(syls)                # all caps: no stress information
        if not any(marked):
            marked = [i == 0 for i in range(len(syls))] if len(syls) > 1 or len(s.split()) == 1 else marked
        parts = []
        for syl, st in zip(syls, marked):
            ps = _syllable(syl, st)
            parts.append(("ˈ" if st else "") + ps)
        words.append("".join(parts))
    return " ".join(words)


_IPA = [("eɪ", "A"), ("aɪ", "I"), ("oʊ", "O"), ("əʊ", "O"), ("aʊ", "W"), ("ɔɪ", "Y"), ("ɚ", "əɹ"),
        ("ɝ", "ɜɹ"), ("tʃ", "ʧ"), ("dʒ", "ʤ"), ("r", "ɹ"), ("g", "ɡ"), ("ɫ", "l"), ("'", "ˈ"), (",", "ˌ")]


def ipa_to_misaki(ps: str) -> str:
    for a, b in _IPA:
        ps = ps.replace(a, b)
    return ps


def misaki_to_ipa(ps: str) -> str:
    """For showing phonemes to people: misaki's shorthand letters back to IPA."""
    for a, b in (("A", "eɪ"), ("I", "aɪ"), ("O", "oʊ"), ("W", "aʊ"), ("Y", "ɔɪ"), ("Q", "əʊ"), ("ᵊ", "ə")):
        ps = ps.replace(a, b)
    return ps


# ------------------------------------------------------------------ word-pack notation

# Word packs use a stricter respelling than the user's list, with no guessing: one vowel per syllable,
# every syllable from this closed key, CAPITALS for the stressed one ("kuh-PUR-nee-uhm"), a leading
# comma for a secondary stress (",neb-yoo-kuhd-NEZ-er").
_PACK_VOWELS = [("air", "ɛɹ"), ("arr", "ær"), ("eer", "ɪɹ"), ("igh", "I"), ("eye", "I"), ("ah", "ɑ"), ("aw", "ɔ"),
                ("ay", "A"), ("ar", "ɑɹ"), ("eh", "ɛ"), ("ee", "i"), ("er", "ɜɹ"), ("ur", "ɜɹ"),
                ("ih", "ɪ"), ("oh", "O"), ("oo", "u"), ("or", "ɔɹ"), ("ow", "W"), ("oy", "Y"),
                ("uh", "ʌ"), ("uu", "ʊ"), ("a", "æ"), ("e", "ɛ"), ("i", "ɪ"), ("o", "ɑ"), ("u", "ʌ")]
_PACK_CONSONANTS = [("tch", "ʧ"), ("ch", "ʧ"), ("sh", "ʃ"), ("zh", "ʒ"), ("th", "θ"), ("dh", "ð"),
                    ("ng", "ŋ"), ("kh", "x"), ("ph", "f")] + [(c, c) for c in "bdfhklmnprstvwz"] + [
                    ("g", "ɡ"), ("j", "ʤ"), ("y", "j")]
KEEP = "="              # a word of a pack phrase that is read the normal way ("= = NOON" for "son of Nun")


def _pack_syllable(syl: str, stressed: bool) -> str | None:
    """Phonemes for one syllable of the pack notation, or None if it isn't valid notation."""
    s, i, out, vowels = syl.lower(), 0, [], 0
    while i < len(s):
        for g, p in _PACK_VOWELS:
            if s.startswith(g, i):
                if not stressed and p in ("ʌ", "ɜɹ"):
                    p = "ə" if p == "ʌ" else "əɹ"
                vowels += 1
                break
        else:
            for g, p in _PACK_CONSONANTS:
                if s.startswith(g, i):
                    break
            else:
                return None
        if not out or out[-1] != p:                     # "arr", "nn" are one sound
            out.append(p)
        i += len(g)
    return "".join(out) if vowels == 1 else None


def pack_phonemes(say: str) -> str | None:
    """Phonemes for a pack entry's respelling, one space-separated group per word of the entry
    (KEEP stays as it is). None if the respelling isn't valid notation."""
    words = []
    for word in say.split():
        if word == KEEP:
            words.append(KEEP)
            continue
        syls = word.split("-")
        parts, stresses = [], 0
        for syl in syls:
            secondary = syl.startswith(",")
            syl = syl.lstrip(",")
            stressed = syl.isupper()
            if not syl or not (stressed or syl.islower()):
                return None
            ps = _pack_syllable(syl, stressed or secondary)
            if ps is None:
                return None
            stresses += stressed
            parts.append(("ˈ" if stressed else "ˌ" if secondary else "") + ps)
        if len(syls) > 1 and not stresses:
            return None
        words.append("".join(parts))
    return " ".join(words) or None


# ------------------------------------------------------------------ scholarly shorthand

_SPLIT = re.compile(r"^([(\[{\"'“‘«]*)(.*?)([)\]}\"'”’»,;:!?.…]*)$", re.S)


def split_word(w: str) -> tuple[str, str, str]:
    """(leading punctuation, core, trailing punctuation). An abbreviation keeps its period in the core
    ("e.g.", "pp.", "U.S."); an ordinary word's full stop goes with the trailing punctuation."""
    m = _SPLIT.match(w)
    if not m:
        return "", w, ""
    lead, core, trail = m.groups()
    if trail.startswith(".") and core:
        dotted = core + "."
        low = fold(dotted)
        if (low in _ABBREV or low in _BEFORE_NUMBER or low in ("ff.", "f.", "al.")
                or re.fullmatch(r"(?:\w\.)+", dotted) or fold(core) in _BOOKS):
            core, trail = dotted, trail[1:]
    return lead, core, trail


_ABBREV = {
    "e.g.": "for example", "eg.": "for example", "i.e.": "that is", "ie.": "that is",
    "cf.": "compare", "viz.": "namely", "etc.": "et cetera", "vs.": "versus", "esp.": "especially",
    "approx.": "approximately", "ca.": "circa", "fig.": "figure", "figs.": "figures",
    "ch.": "chapter", "chap.": "chapter", "chs.": "chapters", "vol.": "volume", "vols.": "volumes",
    "sect.": "section", "sec.": "section", "ibid.": "ibid", "repr.": "reprinted",
}
# Only before a number: "p. 12", "no. 4", "n. 3", "c. 1500", "v. 6", "ff." handled separately.
_BEFORE_NUMBER = {"p.": "page", "pp.": "pages", "no.": "number", "nos.": "numbers", "n.": "note",
                  "nn.": "notes", "c.": "circa", "v.": "verse", "vv.": "verses", "l.": "line", "ll.": "lines",
                  "fol.": "folio", "fols.": "folios", "col.": "column", "cols.": "columns"}
_SENTENCE_ABBREV = {"etc.", "ibid.", "al."}             # often end a sentence: keep the full stop then

_WORD_FIXES = {"yhwh": "Yahweh", "yhvh": "Yahweh", "jhwh": "Yahweh", "jhvh": "Yahweh",
               "LORD": "Lord", "GOD": "God", "LORD'S": "Lord's", "LORD’S": "Lord's"}

# Bible books: abbreviation (folded, no period) -> name.
_BOOKS = {}
for _name, _abbrs in {
    "Genesis": "gen gn", "Exodus": "exod exo ex", "Leviticus": "lev lv", "Numbers": "num nm",
    "Deuteronomy": "deut dt", "Joshua": "josh jos", "Judges": "judg jdg", "Ruth": "ruth rth",
    "Samuel": "sam sm", "Kings": "kgs kings", "Chronicles": "chr chron", "Ezra": "ezra",
    "Nehemiah": "neh", "Esther": "esth est", "Job": "job", "Psalm": "ps psa pss", "Proverbs": "prov prv",
    "Ecclesiastes": "eccl eccles qoh", "Song of Songs": "song", "Isaiah": "isa", "Jeremiah": "jer",
    "Lamentations": "lam", "Ezekiel": "ezek ezk", "Daniel": "dan", "Hosea": "hos", "Joel": "joel",
    "Amos": "amos", "Obadiah": "obad", "Jonah": "jonah jon", "Micah": "mic", "Nahum": "nah",
    "Habakkuk": "hab", "Zephaniah": "zeph", "Haggai": "hag", "Zechariah": "zech", "Malachi": "mal",
    "Matthew": "matt mt", "Mark": "mark mk", "Luke": "luke lk", "John": "john jn", "Acts": "acts",
    "Romans": "rom", "Corinthians": "cor", "Galatians": "gal", "Ephesians": "eph", "Philippians": "phil",
    "Colossians": "col", "Thessalonians": "thess", "Timothy": "tim", "Titus": "titus", "Philemon": "phlm",
    "Hebrews": "heb", "James": "jas", "Peter": "pet", "Jude": "jude", "Revelation": "rev",
}.items():
    for _a in _abbrs.split():
        _BOOKS[_a] = _name
    _BOOKS[_name.split()[0].casefold()] = _name
_BOOKS.update({"psalms": "Psalms", "psalm": "Psalm"})

_ROMAN = re.compile(r"^(?=[MDCLXVI])M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$")
_ROMAN_LOWER = re.compile(r"^(?=[mdclxvi])m{0,3}(cm|cd|d?c{0,3})(xc|xl|l?x{0,3})(ix|iv|v?i{0,3})$")
_COUNTED = {"chapter", "chapters", "part", "parts", "book", "books", "volume", "volumes", "vol.", "ch.",
            "act", "acts", "appendix", "section", "phase", "stage", "war", "psalm", "article", "canto",
            "lecture", "plate", "table", "figure", "fig.", "level", "class", "type", "division", "series",
            "dynasty", "council", "vatican", "scene", "page", "pages", "p.", "pp.", "no.", "number"}
_NOT_REGNAL = {"I", "C", "D", "L", "M", "MD", "DC", "CD", "MC", "DL", "LI", "MI", "MIX", "DI", "CV", "CIV"}
_NUM = re.compile(r"^\d[\d,]*$")
_SENTENCE_END = re.compile(r"[.!?…][\"”’')\]]*$")
# "Job" is the man; "Job growth" and "a new job" aren't.
_WORK_AFTER = {"growth", "security", "market", "creation", "seekers", "seeker", "satisfaction", "description",
               "title", "search", "opportunities", "losses", "loss", "cuts", "training", "applications",
               "application", "offer", "offers", "interview", "performance", "openings", "listings", "posting",
               "postings", "done", "hunting", "status", "stress", "fair", "board", "site", "placement"}
_WORK_BEFORE = {"a", "your", "my", "every", "new", "good", "great", "no"}
_NOTE_MARK = re.compile(r"\[\d{1,3}\]")            # "expanse[1]": a footnote marker, not read
_CHAPTER_START = re.compile(r"^(\d{1,3}):1$")       # how a Bible prints a new chapter: "2:1 Thus…"
# "7then", "45until": a verse number run into the word that opens the verse. Only such opening words
# count, so "300BCE", "1Sam", "24hour" and "5GHz" keep their numbers.
_VERSE_GLUED = re.compile(
    r"^\d{1,3}(?=[“\"‘']?(?i:and|the|then|but|for|now|when|so|if|he|she|they|it|as|who|until|because|therefore|"
    r"behold|thus|also|you|your|we|his|her|their|this|these|that|those|what|how|let|do|not|all|after|before|with|"
    r"from|yet|moreover|again|there|here|are|was|were)\b)")
_RANGE = re.compile(r"^(\d[\d,]*)[–—-](\d[\d,]*)$")
_REF = re.compile(r"^(\d+)[:.](\d+)([a-c]?)(?:[–—-](?:(\d+)[:.])?(\d+)[a-c]?)?$")
_REF_LOOSE = re.compile(r"^(\d+):(\d+)")


def _roman(s: str) -> int:
    vals = {"I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000}
    s = s.upper()
    total = 0
    for a, b in zip(s, s[1:] + " "):
        v = vals[a]
        total += -v if b != " " and vals.get(b, 0) > v else v
    return total


def _ordinal(n: int) -> str:
    try:
        from num2words import num2words
        return num2words(n, to="ordinal")
    except Exception:  # noqa: BLE001
        return {1: "first", 2: "second", 3: "third"}.get(n, f"{n}th")


def _ref_words(m: re.Match) -> str:
    ch, v, _, ch2, v2 = m.groups()
    if ch2:
        return f"{ch}, verse {v}, to {ch2}, verse {v2}"
    if v2:
        return f"{ch}, verses {v} to {v2}"
    return f"{ch}, verse {v}"


def _range_end(a: str, b: str, bc: bool = False) -> str:
    """The end of a range written short, in full: 173–88 → 188, 306–7 → 307, 1567–98 → 1598.
    BC ranges count down ("1114–859 BC", "3000–330 BC"), so they're left as written."""
    da, db = a.replace(",", ""), b.replace(",", "")
    if (not bc and len(db) <= 2 and len(db) < len(da) and int(da[-len(db):]) < int(db)
            and not b.startswith("0")):
        return da[: len(da) - len(db)] + db
    return b


def _strip_marks(core: str) -> str:
    """Transliterated Hebrew/Greek/Arabic ("ḥerem", "ʾĕlōhîm", "šālôm") → letters English can read.
    Ordinary accented words ("café", "Müller") are left alone."""
    if not any(ord(c) > 0xFF or c in "ʾʿ" for c in core):
        return core
    for a, b in (("ʾ", ""), ("ʿ", ""), ("ʼ", ""), ("ʻ", ""), ("ˀ", ""), ("ˁ", ""), ("ʹ", ""),
                 ("š", "sh"), ("Š", "Sh"), ("ṣ", "ts"), ("Ṣ", "Ts"), ("ṯ", "th"), ("ḏ", "d"),
                 ("ə", "e"), ("ᵉ", "e"), ("ᵃ", "a"), ("ᵒ", "o"), ("ı", "i"), ("ʃ", "sh"), ("χ", "kh")):
        core = core.replace(a, b)
    core = "".join(c for c in unicodedata.normalize("NFD", core) if unicodedata.category(c) != "Mn")
    return unicodedata.normalize("NFC", core)


def normalize(words: list[str], lexicon: Lexicon | None = None,
              pack: Pack | None = None) -> list[tuple[str, str | None]]:
    """One (spoken text, phonemes or None) per text word. Phonemes are set for words the user's list
    or a word pack covers. Spoken text may be several words ("for example") or empty."""
    words = [_clean(w, pack is not None) for w in words]
    n = len(words)
    split = [split_word(w) for w in words]
    cores = [c for _, c, _ in split]
    out: list[tuple[str, str | None]] = [("", None)] * n
    in_ref = False
    i = 0
    while i < n:
        lead, core, trail = split[i]
        nxt = cores[i + 1] if i + 1 < n else ""
        prev = cores[i - 1] if i > 0 else ""
        hit = lexicon.match(cores, i) if (lexicon is not None and core) else None
        if hit is None and pack is not None and core:
            hit = pack.match(cores, i)
            if hit and hit[0] > 1 and lexicon is not None and any(lexicon.match(cores, j)
                                                                 for j in range(i + 1, i + hit[0]) if cores[j]):
                hit = pack.match(cores[:i + 1], i)               # just this word, not the phrase
            if hit and (set(hit[1].split()) == {KEEP}
                        or (core == "Job" and (fold(nxt) in _WORK_AFTER or fold(prev) in _WORK_BEFORE))):
                hit = None
        matched_ref = False
        if hit:
            k, ps, _ = hit
            parts = ps.split()
            if len(parts) == k:                                  # one sound per word, for the highlight
                for j, part in enumerate(parts):
                    spoken = words[i + j]
                    if part == KEEP:                             # read as usual, marks and all
                        spoken = _strip_marks(spoken)
                    out[i + j] = (spoken, None if part == KEEP else part)
            else:
                out[i] = (words[i], ps)
                for j in range(i + 1, i + k):
                    out[j] = (words[j], "")
            in_ref = False
            i += k
            continue
        low = core.casefold()
        spoken = None
        if (pack is not None and (m := _CHAPTER_START.match(core)) and nxt[:1].isupper()
                and (i == 0 or (_SENTENCE_END.search(words[i - 1]) and fold(prev).rstrip(".") not in _BOOKS))):
            out[i] = (f"Chapter {m.group(1)}.", None)
            in_ref = False
            i += 1
            continue
        ref_ok = in_ref or (fold(prev).rstrip(".") in _BOOKS)
        if core in _WORD_FIXES or low in _WORD_FIXES:
            spoken = _WORD_FIXES.get(core) or _WORD_FIXES[low]
        elif low in _ABBREV:
            spoken = _ABBREV[low]
            if low in _SENTENCE_ABBREV and (not nxt or nxt[:1].isupper()) and not trail:
                trail = "."
        elif low == "al." and fold(prev) == "et":
            spoken = "al" + ("." if (not nxt or nxt[:1].isupper()) and not trail else "")
        elif low in _BEFORE_NUMBER and (nxt[:1].isdigit() or _ROMAN_LOWER.match(nxt.rstrip("."))):
            spoken = _BEFORE_NUMBER[low]
        elif low in ("ff.", "f.") and (prev[:1].isdigit() or prev.endswith(tuple("0123456789"))):
            spoken = "and following"
        elif core in ("§", "§§"):
            spoken = "section" if core == "§" else "sections"
        elif core.startswith("§") and core[1:2].isdigit():
            spoken = ("sections " if core.startswith("§§") else "section ") + core.lstrip("§")
        elif fold(core).rstrip(".") in _BOOKS and nxt[:1].isdigit() and (
                "." in core or fold(core) not in ("job", "mark", "acts", "song", "john", "ruth", "amos", "jude",
                                                    "joel", "titus", "james", "jonah", "luke")
                or _REF_LOOSE.match(nxt)):
            spoken = _BOOKS[fold(core).rstrip(".")]
            trail = trail.rstrip(".")
            if fold(core).rstrip(".") in ("ps", "psa") and not _REF_LOOSE.match(nxt):
                spoken = "Psalm"
        elif core in ("1", "2", "3", "I", "II", "III") and fold(nxt).rstrip(".") in _BOOKS \
                and fold(nxt).rstrip(".") in ("sam", "sm", "samuel", "kgs", "kings", "chr", "chron", "chronicles",
                                              "cor", "corinthians", "thess", "thessalonians", "tim", "timothy",
                                              "pet", "peter", "john", "jn") \
                and i + 2 < n and cores[i + 2][:1].isdigit():
            spoken = {"1": "First", "I": "First", "2": "Second", "II": "Second", "3": "Third", "III": "Third"}[core]
        elif ref_ok and (m := _REF.match(core)):
            spoken = _ref_words(m)
            matched_ref = True
        elif (m := _RANGE.match(core)):
            bc = fold(nxt).replace(".", "") in ("bc", "bce")
            spoken = f"{m.group(1)} to {_range_end(m.group(1), m.group(2), bc)}"
        elif (rom := re.sub(r"['’]s$", "", core)) and (_ROMAN.match(rom) and rom != "I"
                                                         or (rom == "I" and fold(prev) in _COUNTED)):
            p, poss = fold(prev), core[len(rom):]
            if p in _COUNTED:
                spoken = str(_roman(rom)) + poss
            elif (prev[:1].isupper() and prev.isalpha() and not prev.isupper() and rom not in _NOT_REGNAL
                  and len(rom) <= 5):
                spoken = "the " + _ordinal(_roman(rom)) + poss
        elif _ROMAN_LOWER.match(core) and fold(prev) in ("p.", "pp.", "page", "pages") and len(core) <= 6:
            spoken = str(_roman(core))
        if spoken is None:
            stripped = _strip_marks(core)
            spoken = stripped if stripped != core else None
        if spoken is not None:
            out[i] = (lead + spoken + trail, None)
        else:
            out[i] = (words[i], None)
        in_ref = matched_ref
        i += 1
    return out


# ------------------------------------------------------------------ G2P

_BRACKETS = str.maketrans("[]{}", "()()")
_ALL_CAPS = re.compile(r"(?<![\w’'])[A-Z]{3,}(?!\w)")
_PUNCT_PHONEMES = set(" ,.!?;:—…\"“”()")


class G2P:
    """Words → phonemes with misaki (espeak-ng as its fallback for unknown words), or espeak-ng alone
    when misaki isn't available. `espeak` is (library path, data path)."""

    def __init__(self, british: bool, espeak: tuple[str, str] | None) -> None:
        self.british = british
        self._espeak = espeak
        self._misaki = None
        self._backend = None            # phonemizer EspeakBackend for the espeak-only path
        self.kind = None
        self._lock = threading.RLock()  # narration and previews share one converter

    def _setup_espeak(self) -> None:
        from phonemizer.backend.espeak.wrapper import EspeakWrapper
        if self._espeak:
            lib, data = self._espeak
            EspeakWrapper.set_library(lib)
            EspeakWrapper.set_data_path(data)

    def load(self) -> None:
        with self._lock:
            self._load()

    def _load(self) -> None:
        if self.kind is not None:
            return
        self._setup_espeak()
        try:
            from misaki import en, espeak
            try:
                fallback = espeak.EspeakFallback(british=self.british)
            except Exception:  # noqa: BLE001
                fallback = None
            self._misaki = en.G2P(trf=False, british=self.british, fallback=fallback, unk="")
            self.kind = "misaki"
        except Exception as e:  # noqa: BLE001 — keep speaking with espeak alone
            import sys
            print(f"misaki unavailable ({e!r}); using espeak-ng", file=sys.stderr)
            from phonemizer.backend import EspeakBackend
            self._backend = EspeakBackend(language="en-gb" if self.british else "en-us",
                                          preserve_punctuation=True, with_stress=True)
            self.kind = "espeak"

    def _uncapped(self, m: re.Match) -> str:
        """An all-capitals word as an ordinary one: when the dictionary knows it that way and not as
        written, when it names a book of the Bible, or when it is too long to be initials. "NASA",
        "ESV" and "JSOT" stay."""
        word, lx = m.group(0), self._misaki.lexicon
        for form in (word, word.title(), word.lower()):
            if form in lx.golds or form in lx.silvers:
                return form
        name = word.title()
        if name in _BOOKS.values() or (len(word) >= 6 and set(word) & set("AEIOUY")
                                       and not re.search(r"[^AEIOUY]{4}", word)):      # not "LGBTQIA"
            return name
        return word

    def phonemize_word(self, word: str) -> str:
        return " ".join(p for p in self.phonemize([word]) if p).strip()

    def phonemize(self, texts: list[str]) -> list[str]:
        """Phonemes for each item of `texts` (each one a word or a few), read as one running sentence
        so context (part of speech, "the" before a vowel) still counts."""
        if not texts:
            return []
        with self._lock:
            return self._phonemize(texts)

    def _phonemize(self, texts: list[str]) -> list[str]:
        self._load()
        if self.kind == "espeak":
            res = self._backend.phonemize([t if t.strip() else "" for t in texts], strip=True)
            return [r.strip() for r in res]
        # misaki reads square brackets and braces as its own markup and drops the words around them.
        texts = [t.translate(_BRACKETS) for t in texts]
        # It also spells out a capitalized heading ("MATTHEW") letter by letter.
        texts = [_ALL_CAPS.sub(self._uncapped, t) for t in texts]
        # One running text; each token is attributed to the item its characters fall in.
        starts, pos, text = [], 0, ""
        for t in texts:
            if text:
                text += " "
            starts.append(len(text))
            text += t
        _, tokens = self._misaki(text)
        out = ["" for _ in texts]
        cursor, item = 0, 0
        for tk in tokens:
            at = text.find(tk.text, cursor) if tk.text else -1
            if at >= 0:
                cursor = at + len(tk.text)
                while item + 1 < len(texts) and at >= starts[item + 1]:
                    item += 1
            ps = tk.phonemes or ""
            if ps:
                out[item] += ps
            if tk.whitespace and out[item] and not out[item].endswith(" "):
                out[item] += " "
        return [o.strip() for o in out]


def _clean(word: str, bible: bool) -> str:
    """The word without what's printed beside the text rather than part of it: footnote markers,
    and (with the Bible pack on) a verse number run into the next word."""
    word = _NOTE_MARK.sub("", word)
    return _VERSE_GLUED.sub("", word) if bible else word


def _pieces(words: list[str]) -> tuple[list[str], list[int]]:
    """Words joined by a long dash ("Moses—and", as Bibles print them) taken apart so each can be
    looked up, with the index of the text word each piece came from."""
    pieces, owner = [], []
    for k, w in enumerate(words):
        for part in re.split(r"(?<=\D—)(?=[^\W\d_])|(?<=\D--)(?=[^\W\d_])", w):
            pieces.append(part)
            owner.append(k)
    return pieces, owner


def word_phonemes(words: list[str], g2p: G2P, lexicon: Lexicon | None, pack: Pack | None = None) -> list[str]:
    """Phonemes for each whitespace-separated word of a chunk (possibly several spoken words, or "")."""
    pieces, owner = _pieces(words)
    out: list[list[str]] = [[] for _ in words]
    for k, ps in zip(owner, _piece_phonemes(pieces, g2p, lexicon, pack)):
        out[k].append(ps)
    return [" ".join(p for p in parts if p) for parts in out]


def _piece_phonemes(words: list[str], g2p: G2P, lexicon: Lexicon | None, pack: Pack | None) -> list[str]:
    norm = normalize(words, lexicon, pack)
    todo = [k for k, (_, ps) in enumerate(norm) if ps is None]
    spoken = g2p.phonemize([norm[k][0] for k in todo])
    out = [ps or "" for _, ps in norm]
    for k, ps in zip(todo, spoken):
        out[k] = ps
    # A list entry's phonemes carry no punctuation; keep the pause the text asked for.
    for k, (_, ps) in enumerate(norm):
        if ps is not None:
            trail = split_word(_clean(words[k], pack is not None))[2]
            marks = "".join(c for c in trail if c in ",.!?;:")
            out[k] = ps + marks
    return out
