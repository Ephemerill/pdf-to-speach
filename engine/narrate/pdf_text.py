"""Extract clean, readable text from a PDF for narration.

`extract` returns the text page by page (so the app can narrate any set of pages without coming
back here) plus an outline — the PDF's own bookmarks when it has them, otherwise headings found by
looking at font sizes and "Chapter N"-style lines — so whole chapters can be picked by name.

Every block is also classified — body text, page number, running header/footer, footnote or
endnote — and note reference marks (the little raised "12" after a word) are found inside body
lines, so the app can offer both a clean reading (the default) and a literal one without coming
back here.
"""
from __future__ import annotations

import os
import re
import time
from collections import Counter
from dataclasses import dataclass, field
from itertools import product
from typing import Callable

import pymupdf as fitz

from . import chapters


@dataclass
class Section:
    title: str
    level: int      # 1 = top level
    first: int      # 1-based page numbers, inclusive
    last: int


@dataclass
class Document:
    name: str
    path: str
    pages: int
    page_blocks: list[list[str]]                # body text blocks per page, in reading order (notes, page numbers,
                                                #   running heads and note marks skipped)
    page_blocks_all: list[list[str]] = field(default_factory=list)   # everything, read literally
    outline: list[Section] = field(default_factory=list)
    outline_source: str = "none"                # "bookmarks" | "headings" | "none"
    scanned_pages: list[int] = field(default_factory=list)   # 1-based pages that are pictures with no text layer

    @property
    def paragraphs(self) -> list[str]:
        return join_paragraphs(self.page_blocks)


_WS = re.compile(r"[ \t ]+")
_TEXT_FLAGS = fitz.TEXT_PRESERVE_LIGATURES | fitz.TEXT_PRESERVE_WHITESPACE
# Glyphs a font gives no Unicode for come out as U+FFFD or a private-use code (they show as "?" boxes).
_UNREADABLE = "\ufffd\ue000-\uf01f\uf100-\uf8ff\U00100000-\U0010fffd"
_GLYPH_BASE = 0x100000      # U+FFFD stands for any unnamed glyph; _page_dict tells them apart by number
_HYPHEN_BREAK = re.compile(rf"([\w{_UNREADABLE}])-\n([\w{_UNREADABLE}])")
_LINE_BREAK = re.compile(r"(?<![.!?:;])\n(?!\n)")
_PAGE_NUMBER = re.compile(r"^\s*[-–—(\[]?\s*(page\s*|p\.\s*)?\d{1,4}(\s*(of|/)\s*\d{1,4})?\s*[-–—)\]]?\s*$", re.I)
# Front-matter page numbers (only trusted in the top/bottom margin: "mix" is a word too).
_ROMAN_PAGE = re.compile(r"^\s*[-–—(\[]?\s*(?=[ivxlc]+\b)c{0,3}(xc|xl|l?x{0,3})(ix|iv|v?i{0,3})\s*[-–—)\]]?\s*$")
_MOSTLY_SYMBOLS = re.compile(r"[A-Za-z]")
_SENTENCE_END = (".", "!", "?", '"', ":", ")")


def _clean_block(raw: str) -> str:
    raw = raw.replace("\r", "")
    raw = _HYPHEN_BREAK.sub(r"\1\2", raw)          # re-join words split across lines
    raw = _LINE_BREAK.sub(" ", raw)                 # soft line breaks inside a paragraph
    raw = raw.replace("\n", " ")
    raw = _WS.sub(" ", raw).strip()
    # Ligatures and odd glyphs that trip up the phonemizer
    raw = (raw.replace("ﬁ", "fi").replace("ﬂ", "fl").replace("ﬀ", "ff")
              .replace("ﬃ", "ffi").replace("ﬄ", "ffl").replace("ﬅ", "ft").replace("ﬆ", "st")
              .replace("’", "'").replace("‘", "'").replace("“", '"')
              .replace("”", '"').replace("–", "-").replace("—", " - ")
              .replace("…", "..."))
    return raw


def _is_noise(block: str) -> bool:
    if not block:
        return True
    if _PAGE_NUMBER.match(block):
        return True
    letters = len(_MOSTLY_SYMBOLS.findall(block))
    if letters < max(3, len(block) * 0.4):          # tables, figure axes, math soup
        return True
    return False


def join_paragraphs(page_blocks: list[list[str]]) -> list[str]:
    """Blocks of consecutive pages → paragraphs, re-joining paragraphs cut by a page break."""
    paragraphs: list[str] = []
    for page in page_blocks:
        for block in page:
            if paragraphs and not paragraphs[-1].rstrip().endswith(_SENTENCE_END) and block and block[0].islower():
                paragraphs[-1] = paragraphs[-1] + " " + block
            else:
                paragraphs.append(block)
    return paragraphs


# ------------------------------------------------------------------ unreadable glyphs
#
# Converted ebooks often draw "fi", "Th" or "ft" as one glyph and don't say which letters it stands
# for. The letters are recovered from the words around it: whichever spelling turns "\ufffdrst" or
# "A\ue09der" into a real word, with the whole document voting on what each code means.

_GLYPHS = ("fi", "fl", "ff", "ffi", "ffl", "ft", "Th", "tt", "ti", "fj", "fb", "fh", "fk", "ct", "st")
_UNREADABLE_CHAR = re.compile(f"[{_UNREADABLE}]")
_SYMBOL_FONT = re.compile("[\uf020-\uf0ff]")     # Word's Symbol and Wingdings codes: bullets, never letters
_BROKEN_WORD = re.compile(rf"(?:[^\W\d_]|[{_UNREADABLE}])*[{_UNREADABLE}](?:[^\W\d_]|[{_UNREADABLE}])*")
_WORD = re.compile(r"[^\W\d_]{3,}")
_WORD_LIST = "/usr/share/dict/words"                    # on every Mac
_SUFFIXES = (("ies", "y"), ("ied", "y"), ("es", ""), ("s", ""), ("ed", ""), ("ed", "e"), ("d", ""),
             ("ing", ""), ("ing", "e"), ("er", ""), ("est", ""), ("ly", ""))


def _page_dict(page: fitz.Page) -> dict:
    """The page's text dict (reading order). Where the font names no character, MuPDF writes the same
    U+FFFD for "fi" as for "fl", so each is replaced by a code carrying its glyph number."""
    d = page.get_text("dict", sort=True, flags=_TEXT_FLAGS)
    if not any("\ufffd" in s["text"] for b in d["blocks"] for ln in b.get("lines", []) for s in ln["spans"]):
        return d

    def at(point) -> tuple[float, float]:
        return round(point[0], 1), round(point[1], 1)

    try:
        numbers = {at(c[2]): c[1] for span in page.get_texttrace() for c in span["chars"] if c[0] == 0xFFFD}
        d = page.get_text("rawdict", sort=True, flags=_TEXT_FLAGS)
    except Exception:  # noqa: BLE001
        return d
    for b in d["blocks"]:
        for ln in b.get("lines", []):
            for s in ln["spans"]:
                s["text"] = "".join(
                    chr(_GLYPH_BASE + numbers[at(c["origin"])])
                    if c["c"] == "\ufffd" and 0 <= numbers.get(at(c["origin"]), -1) < 0xFFFD else c["c"]
                    for c in s.pop("chars"))
    return d


class _Glyphs:
    """Reads a document's unreadable glyphs back as letters."""

    def __init__(self, texts: list[str]):
        broken: Counter = Counter()
        for t in texts:
            if _UNREADABLE_CHAR.search(t):
                broken.update(_BROKEN_WORD.findall(t))
        self.words: set[str] = set()
        self.votes: dict[str, Counter] = {}      # code → letters → how many different words they complete
        self.meaning: dict[str, str] = {}        # code → its letters, where the words agree
        if not broken:
            return
        try:
            with open(_WORD_LIST, encoding="utf-8", errors="ignore") as f:
                self.words = {w.strip().lower() for w in f}
        except OSError:
            pass
        for t in texts:                                  # the document's own intact words count too
            self.words.update(w.lower() for w in _WORD.findall(_BROKEN_WORD.sub(" ", t)))
        total: Counter = Counter()
        for word in broken:
            fits = self._fits(word)
            for char, letters in {pair for spelling in fits for pair in spelling}:
                self.votes.setdefault(char, Counter())[letters] += 1
            total.update({char for spelling in fits for char, _ in spelling})
        for char, counts in self.votes.items():
            letters = max(counts, key=lambda g: (counts[g], -_GLYPHS.index(g)))     # ties: the commoner ligature
            if counts[letters] >= total[char] * 0.7:
                self.meaning[char] = letters

    def _known(self, word: str) -> bool:
        w = word.lower()
        if w in self.words:
            return True
        return any(w.endswith(end) and len(w) - len(end) >= 3 and w[:-len(end)] + base in self.words
                   for end, base in _SUFFIXES)

    def _fits(self, word: str) -> list[list[tuple[str, str]]]:
        """Every way of reading the word's unreadable glyphs that gives a real word."""
        chars = list(dict.fromkeys(_UNREADABLE_CHAR.findall(word)))
        if len(chars) > 2 or len(word) < 2:
            return []
        out = []
        for combo in product(_GLYPHS, repeat=len(chars)):
            spelled = word
            for char, letters in zip(chars, combo):
                spelled = spelled.replace(char, letters)
            if "Th" in spelled[1:] and "Th" in combo:    # the capital ligature only opens a word
                continue
            if self._known(spelled):
                out.append(list(zip(chars, combo)))
        return out

    def _spell(self, m: re.Match) -> str:
        word = m.group(0)
        # A glyph is the same letters everywhere, so an agreed meaning wins even where it gives a word
        # the list lacks (a name, "Mafico") and another reading happens to be in it ("Matico").
        for char, letters in self.meaning.items():
            word = word.replace(char, letters)
        if not _UNREADABLE_CHAR.search(word):
            return word
        fits = self._fits(word)                          # no agreement: judge this word by itself
        if fits:
            for char, letters in max(fits, key=lambda f: sum(self.votes.get(c, {}).get(l, 0) for c, l in f)):
                word = word.replace(char, letters)
            return word
        return _UNREADABLE_CHAR.sub(lambda c: max(self.votes[c[0]], key=lambda g: (self.votes[c[0]][g], -_GLYPHS.index(g))) if c[0] in self.votes else "", word)

    def fix(self, text: str) -> str:
        if _SYMBOL_FONT.search(text):
            text = _WS.sub(" ", _SYMBOL_FONT.sub("", text)).strip()
        if not _UNREADABLE_CHAR.search(text):
            return text
        # A glyph standing on its own (an icon, a fancy bullet) spells nothing and is left out.
        text = _BROKEN_WORD.sub(lambda m: self._spell(m) if len(m[0]) > 1 else "", text)
        return _WS.sub(" ", text).strip()


# ------------------------------------------------------------------ outline

def _bookmark_outline(doc: fitz.Document) -> list[Section]:
    toc = [(lvl, str(title).strip(), page) for lvl, title, page in doc.get_toc(simple=True)
           if isinstance(page, int) and page >= 1 and str(title).strip()]
    if not toc:
        return []
    toc = _infer_levels(toc)
    # Keep it usable: parts, chapters and their sections; anything deeper is left out.
    toc = [t for t in toc if t[0] <= 3]
    return _close_sections(toc, doc.page_count)


_PART = re.compile(r"^(part|book)\s+([ivxlc]{1,6}|\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten)\b", re.I)
_CHAPTER = re.compile(r"^(chapter|lecture|lesson|unit)\s+\w+|^\d{1,3}[.:)]?\s+[A-Z]", re.I)
_LEADING_NUMBER = re.compile(r"^(\d{1,3})[.:)]?\s+[A-Z]")
_MATTER = re.compile(
    r"^(introduction|preface|foreword|prologue|epilogue|afterword|appendix|index|glossary|bibliography|references|"
    r"notes|acknowledg\w*|contents|table of contents|copyright|dedication|about the authors?)\b", re.I)


def _infer_levels(entries: list[tuple[int, str, int]]) -> list[tuple[int, str, int]]:
    """Many PDFs (ebook conversions especially) list every heading at one level: "Part I", "Chapter 1",
    and each of the chapter's sections side by side. Then a chapter would end at its first section.
    Rebuild the tree from the titles: parts on top, chapters under them, everything else under the
    chapter (or part, or introduction) before it. Front and back matter (Introduction, Appendix,
    Index…) before the first chapter or after the last stays at the top."""
    if len({lvl for lvl, _, _ in entries}) != 1:
        return entries                       # the file already has a hierarchy: trust it
    chapters = [i for i, (_, t, _) in enumerate(entries) if _CHAPTER.match(t)]
    # A title that merely starts with a number isn't a chapter number unless the numbers count up:
    # "1 Samuel", "2 Samuel", "1 Kings" are books.
    numbers = [int(m.group(1)) for i in chapters if (m := _LEADING_NUMBER.match(entries[i][1]))]
    if len(numbers) >= 2 and sum(b == a + 1 for a, b in zip(numbers, numbers[1:])) < 0.6 * (len(numbers) - 1):
        chapters = [i for i in chapters if not _LEADING_NUMBER.match(entries[i][1])]
    if len(chapters) < 2:
        return entries
    numbered = set(chapters)
    has_parts = sum(1 for _, t, _ in entries if _PART.match(t)) >= 2
    chapter_level = 2 if has_parts else 1
    first, last = chapters[0], chapters[-1]
    out: list[tuple[int, str, int]] = []
    owner: int | None = None                 # level of the heading the next sections belong to
    for i, (_, title, page) in enumerate(entries):
        if has_parts and _PART.match(title):
            lvl = owner = 1
        elif i in numbered:
            lvl = owner = chapter_level
        elif _MATTER.match(title) and (i < first or i > last):
            lvl = owner = 1
        else:
            lvl = owner + 1 if owner is not None else 1
        out.append((lvl, title, page))
    return out


def _close_sections(entries: list[tuple[int, str, int]], page_count: int,
                    midway: set[tuple[str, int]] = frozenset()) -> list[Section]:
    """Each entry runs until the next entry at its level or above (or the end of the document). One that
    is followed by an entry starting `midway` down a page takes that page too."""
    entries = sorted(entries, key=lambda e: e[2])      # stable: a parent stays ahead of a child on the same page
    out: list[Section] = []
    for i, (lvl, title, page) in enumerate(entries):
        last = page_count
        for lvl2, title2, page2 in entries[i + 1:]:
            if lvl2 <= lvl:
                last = max(page, page2 - 1 if (title2, page2) not in midway else page2) if page2 > page else page
                break
        out.append(Section(title=title[:120], level=max(1, lvl), first=min(page, page_count), last=min(last, page_count)))
    # A book that ends on the page where the next begins still holds its own last chapter there.
    owners: list[Section] = []
    for section in out:
        while owners and owners[-1].level >= section.level:
            owners.pop()
        for owner in owners:
            owner.last = max(owner.last, section.last)
        owners.append(section)
    return out


_HEADING_PAGES = 10000    # pages looked through for chapters


def _links(doc: fitz.Document) -> Callable[[int], list]:
    """Each page's links into the document, as chapters.find wants them."""
    cache: dict[int, list] = {}

    def on(pno: int) -> list:
        if pno not in cache:
            found = []
            try:
                page = doc[pno]
                w, h = page.rect.width or 1, page.rect.height or 1
                for link in page.get_links():
                    if link.get("kind") in (fitz.LINK_GOTO, fitz.LINK_NAMED):
                        r, target = link["from"], link.get("page", -1)      # already as the page is seen
                        r.normalize()
                        found.append((r.x0 / w, r.y0 / h, r.x1 / w, r.y1 / h, int(target)))
            except Exception:  # noqa: BLE001 — a broken link table just means no links
                pass
            cache[pno] = found
        return cache[pno]

    return on


def _chapter_lines(page: fitz.Page, d: dict) -> list:
    turn = tuple(page.rotation_matrix) if page.rotation else None
    return chapters.page_lines(page.number, d, page.rect.width, page.rect.height, turn)


def _chapter_pages(doc: fitz.Document, progress: Callable[[str], None] | None,
                   known: dict[int, list] | None) -> "chapters.Book":
    """`known` holds the lines of pages `extract` already read (0-based), so a big book isn't walked
    twice; only pages outside the extracted range are read here."""
    known = known or {}
    pages = []
    limit = min(doc.page_count, _HEADING_PAGES)
    for pno in range(limit):
        lines = known.get(pno)
        if lines is None:
            if progress and pno % 50 == 0:
                progress(f"Looking for chapters… page {pno + 1} of {limit}")
            try:
                page = doc[pno]
                lines = _chapter_lines(page, _page_dict(page))
            except Exception:  # noqa: BLE001
                lines = []
        pages.append(lines)
    return chapters.Book(pages)


def _heading_outline(doc: fitz.Document, progress: Callable[[str], None] | None = None,
                     known: dict[int, list] | None = None) -> list[Section]:
    """No bookmarks: find the chapters from the contents pages, the numbering and the type."""
    book = _chapter_pages(doc, progress, known)
    entries = chapters.find(book, _links(doc))
    if not entries:
        return []
    return _close_sections(entries, doc.page_count, book.midway)


# ------------------------------------------------------------------ page anatomy
#
# Reading a scholarly PDF aloud literally means hearing "142 Journal of River Studies" at every page
# turn, "traders twelve" in the middle of sentences and the footnotes read as if they were the text.
# So every block is classified from its position, size and neighbours:
#
#   page number   a lone number (or "Page 3 of 9", "– 12 –", "xii") — roman numerals only in the margins
#   header        a running head/foot: short, in the top/bottom margin, repeated across pages once its
#                 digits are ignored ("142 JOURNAL…", "Downloaded from … on 12 Oct"), or rotated margin text
#   footnote      the run of smaller-than-body blocks at the foot of the page that starts with a note
#                 mark ("12 See…", "* Equal contribution", a raised "3"), or anything under the short
#                 rule LaTeX/Word draw above notes. Once a document's note size is known, unmarked runs
#                 of that size at the foot (a note continued from the previous page) count too.
#   endnote       the numbered notes at the end of a chapter or book (see `_endnotes`)
#
# Inside body lines, note marks are small raised digits/symbols right after a word or punctuation
# ("traders¹²,"); they're dropped from the clean text. A raised digit after a digit or a lone letter is
# a power (10⁹, n²) and stays.

_NOTE_MARK = re.compile(r"^\s*(\d{1,3}|[*∗†‡§¶#]{1,3})\s*$")
_NOTE_START = re.compile(r"^\s*(\d{1,3}|[*∗†‡§¶]{1,3}|\(\d{1,3}\)|\[\d{1,3}\])[.)]?\s*\S")
_NUMBERED_HEAD = re.compile(r"^\s*\d{1,4}\s|\s\d{1,4}\s*$")
_MARGIN = 0.09          # top/bottom fraction of the page where running heads and page numbers live


@dataclass
class _Block:
    text: str           # clean: note marks removed
    full: str           # literal
    size: float         # dominant font size
    top: float
    bottom: float
    rotated: bool
    marked: bool        # starts with a note mark (typed or raised)
    kind: str = "body"
    x0: float = 0.0
    x1: float = 0.0
    marks: list[int] = field(default_factory=list)   # numbers of the note marks dropped from its text


def _span_join(parts: list[tuple[str, tuple]]) -> str:
    """Spans of one line → text, adding the space PDFs often leave implicit (a gap between glyph runs)."""
    out = ""
    prev_x1 = None
    for text, bbox in parts:
        if out and prev_x1 is not None and bbox[0] - prev_x1 > 1.5 and not out.endswith(" ") and not text.startswith(" "):
            out += " "
        out += text
        prev_x1 = bbox[2]
    return out


_MARGIN_NUMBER = re.compile(r"^\s*[\[(]?\d{1,4}[\])]?\s*$")


def _margin_lines(b: dict) -> set[int]:
    """Indexes of a block's lines that are lone numbers standing outside the other lines (the
    reference pagination scholarly editions print in the margin, e.g. Adam–Tannery's "19"), which
    a scan's OCR layer folds into the paragraph beside them."""
    lines = b.get("lines", [])
    out: set[int] = set()
    texts = ["".join(s.get("text", "") for s in ln.get("spans", [])) for ln in lines]
    for i, (ln, t) in enumerate(zip(lines, texts)):
        if not _MARGIN_NUMBER.match(t) or not t.strip():
            continue
        others = [o["bbox"] for j, o in enumerate(lines) if j != i and texts[j].strip() and not _MARGIN_NUMBER.match(texts[j])]
        if not others:
            continue
        x0, _, x1, _ = ln["bbox"]
        if x1 < min(o[0] for o in others) - 2 or x0 > max(o[2] for o in others) + 2:
            out.add(i)
    return out


def _read_blocks(d: dict, margin_numbers: bool = False) -> list[_Block]:
    """Blocks of a page's text dict (extracted with sort=True: reading order). With `margin_numbers`
    (a book spread), lone numbers in the margin beside a paragraph are left out of the clean text."""
    blocks: list[_Block] = []
    for b in d.get("blocks", []):
        if b.get("type") != 0:
            continue
        full_lines, clean_lines = [], []
        size_chars: Counter = Counter()
        rotated = 0
        marked = False
        marks: list[int] = []
        skip = _margin_lines(b) if margin_numbers else set()
        for li, line in enumerate(b.get("lines", [])):
            spans = [s for s in line.get("spans", []) if s.get("text")]
            if not spans:
                continue
            if li in skip:
                full_lines.append(_span_join([(s["text"], s["bbox"]) for s in spans]))
                continue
            if abs(line.get("dir", (1, 0))[1]) > 0.1:
                rotated += 1
            weights: Counter = Counter()
            for s in spans:
                weights[round(s["size"] * 2) / 2] += len(s["text"].strip())
            main = weights.most_common(1)[0][0] if weights else spans[0]["size"]
            baseline = max((s["origin"][1] for s in spans if abs(s["size"] - main) < 0.6), default=spans[0]["origin"][1])
            full, clean = [], []
            for si, s in enumerate(spans):
                t = s["text"]
                full.append((t, s["bbox"]))
                raised = (s.get("flags", 0) & 1) or (s["size"] <= main * 0.82 and s["origin"][1] < baseline - main * 0.12)
                is_mark = bool(raised and _NOTE_MARK.match(t))
                if is_mark:
                    if li == 0 and si == 0:
                        marked = True                      # a note that opens with a raised number
                    prev = "".join(x for x, _ in clean).rstrip()
                    # After a word or punctuation it's a note mark; after a digit or a one-letter
                    # variable it's a power (10⁹, n²) and stays.
                    last = prev.split()[-1] if prev else ""
                    after_word = bool(last) and (last[-1] in ".,;:!?)\"'’”]" or (last[-1].isalpha() and len(last) >= 2))
                    if after_word or not prev:
                        if prev and t.strip().isdigit():
                            marks.append(int(t))
                        continue                           # drop it from the clean text
                clean.append((t, s["bbox"]))
                size_chars[round(s["size"] * 2) / 2] += len(t.strip())
            full_lines.append(_span_join(full))
            clean_lines.append(_span_join(clean))
        if not full_lines:
            continue
        full = _clean_block("\n".join(full_lines))
        clean = _clean_block("\n".join(clean_lines))
        if not full:
            continue
        size = size_chars.most_common(1)[0][0] if size_chars else 0.0
        x0, y0, x1, y1 = b["bbox"]
        blocks.append(_Block(text=clean, full=full, size=size, top=y0, bottom=y1,
                             rotated=rotated == len(full_lines),
                             marked=marked or bool(_NOTE_START.match(clean if skip else full)), x0=x0, x1=x1,
                             marks=marks))
    return blocks


# ------------------------------------------------------------------ book spreads
#
# A scan of an open book often puts two book pages side by side on one landscape PDF page. Read in
# plain top-to-bottom order, the lines of the two pages interleave. A spread is a landscape page whose
# text leaves a clear vertical gutter near the middle, with a fair share of the text on either side;
# each half is then read (and its running head, page number and notes recognised) as a page of its own.

def _spread_gutter(d: dict, rect: fitz.Rect) -> float | None:
    """The x of the gutter between the two book pages of a spread, or None for an ordinary page."""
    w, h = rect.width, rect.height
    if w < h * 1.2:
        return None
    spans: list[tuple[float, float, int]] = []
    for b in d.get("blocks", []):
        if b.get("type") != 0:
            continue
        n = sum(len(s.get("text", "").strip()) for ln in b.get("lines", []) for s in ln.get("spans", []))
        if n >= 20:                                  # margin numbers and specks don't block a gutter
            spans.append((b["bbox"][0], b["bbox"][2], n))
    total = sum(n for _, _, n in spans)
    if total < 400:
        return None
    lo, hi = rect.x0 + w * 0.38, rect.x0 + w * 0.62
    # The widest stretch of the middle band no text block crosses.
    cuts = sorted([(max(lo, x0), min(hi, x1)) for x0, x1, _ in spans if x1 > lo and x0 < hi])
    best, edge = (0.0, None), lo
    for x0, x1 in cuts + [(hi, hi)]:
        if x0 - edge > best[0]:
            best = (x0 - edge, (edge + x0) / 2)
        edge = max(edge, x1)
    width, gutter = best
    if gutter is None or width < w * 0.02:
        return None
    left = sum(n for x0, x1, n in spans if x1 <= gutter)
    right = sum(n for x0, x1, n in spans if x0 >= gutter)
    if min(left, right) < total * 0.2:
        return None
    return gutter


def _spread_halves(d: dict, gutter: float) -> tuple[dict, dict]:
    """The spread's text dict split into its left and right page, each still top to bottom."""
    def side(left: bool) -> dict:
        return {**d, "blocks": [b for b in d.get("blocks", [])
                                if ((b["bbox"][0] + b["bbox"][2]) / 2 < gutter) == left]}
    return side(True), side(False)


def _note_rule(page: fitz.Page, half: tuple[float, float] | None = None,
               drawings: list | None = None) -> float | None:
    """The y of the short horizontal rule above footnotes, if the page (or, on a spread, the half
    between the x's of `half`) has one."""
    h = page.rect.height
    left, w = (half[0], half[1] - half[0]) if half else (0.0, page.rect.width)
    best = None
    if drawings is None:
        try:
            drawings = page.get_drawings()
        except Exception:  # noqa: BLE001
            return None
    for dr in drawings:
        r = dr.get("rect")
        if r is None or r.height > 1.5 or not (25 <= r.width <= w * 0.45):
            continue
        if not (h * 0.4 <= r.y0 <= h * (1 - _MARGIN * 0.5)) or r.x0 - left > w * 0.45 or (half and r.x0 < left):
            continue
        if best is None or r.y0 > best:   # the lowest one: tables and figures sit higher up
            best = r.y0
    return best


def _classify(pages: list[list[_Block]], rules: list[float | None], heights: list[float],
              halves: list[bool] | None = None, slides: bool = False, notes_only: bool = False) -> None:
    """Fill in each block's kind (see the comment at the top of this section). `halves` marks the
    entries of `pages` that are one book page of a spread, where book furniture is looked for too.
    On `slides` small print at the bottom is part of the slide, not a footnote, and a line repeated on
    every slide is a footer only if it sits in the margin."""
    sizes: Counter = Counter()
    for page in pages:
        for b in page:
            sizes[b.size] += len(b.full)
    if not sizes:
        return
    body = sizes.most_common(1)[0][0]
    small = body * 0.92
    if notes_only:
        _endnotes(pages, small)
        return

    # Running heads: digits ignored, repeated in the margins of many pages.
    def key(t: str) -> str:
        return re.sub(r"\d+", "#", t.lower()).strip()
    n = len(pages)
    margin_counts: Counter = Counter()
    exact_counts: Counter = Counter()
    for page, h in zip(pages, heights):
        seen, seen_exact = set(), set()
        for b in page:
            if len(b.full) < 150 and (b.bottom < h * _MARGIN * 1.4 or b.top > h * (1 - _MARGIN * 1.4)):
                seen.add(key(b.full))
            if len(b.full) < 120:
                seen_exact.add(b.full)
        margin_counts.update(seen); exact_counts.update(seen_exact)
    repeat = max(3, n * 0.2)

    for page, h in zip(pages, heights):
        for b in page:
            in_margin = b.bottom < h * _MARGIN * 1.4 or b.top > h * (1 - _MARGIN * 1.4)
            if _PAGE_NUMBER.match(b.full) or (in_margin and _ROMAN_PAGE.match(b.full)):
                b.kind = "page_number"
            elif b.rotated and len(b.full) < 200:
                b.kind = "header"                      # sideways margin stamps ("arXiv:… 2 Aug 2023")
            elif in_margin and len(b.full) < 150 and n >= 3 and margin_counts[key(b.full)] >= repeat:
                b.kind = "header"
            elif in_margin and len(b.full) < 100 and margin_counts[key(b.full)] >= 2 and _NUMBERED_HEAD.search(b.full):
                b.kind = "header"                      # "142 JOURNAL…" on even pages, "…TRADE 143" on odd ones
            elif not slides and n >= 4 and len(b.full) < 120 and exact_counts[b.full] >= max(3, n * 0.4):
                b.kind = "header"

    for page, h, half in zip(pages, heights, halves or [False] * n):
        if half:
            _book_furniture(page, h)

    def foot_run(page: list[_Block]) -> list[_Block]:
        """Body blocks at the bottom of the page with nothing body-sized below them."""
        run: list[_Block] = []
        for b in sorted((b for b in page if b.kind == "body"), key=lambda b: b.top, reverse=True):
            if b.size <= small:
                run.append(b)
            else:
                break
        return run[::-1]

    if slides:
        return
    note_sizes: Counter = Counter()
    for page, rule, h in zip(pages, rules, heights):
        if rule is not None:
            below = [b for b in page if b.kind == "body" and b.top >= rule - 2 and b.size <= body * 1.02]
            if below:
                for b in below:
                    b.kind = "footnote"; note_sizes[b.size] += 1
                continue
        run = [b for b in foot_run(page) if b.top > h * 0.45]
        # The run counts as notes from its first marked block down.
        for i, b in enumerate(run):
            if b.marked:
                for c in run[i:]:
                    c.kind = "footnote"; note_sizes[c.size] += 1
                break
    # Second pass: unmarked runs set in the document's note size (a note carried over from the page before).
    if note_sizes:
        note = note_sizes.most_common(1)[0][0]
        for page, h in zip(pages, heights):
            for b in foot_run(page):
                if b.top > h * 0.45 and abs(b.size - note) <= 0.5:
                    b.kind = "footnote"

    _endnotes(pages, small)


# Endnotes: the numbered list a book prints at the end of each chapter (or in a "Notes" section at
# the back) instead of at the foot of each page. It can fill whole pages, so the foot-of-page test
# above only ever catches its last few entries. A list counts as notes when it numbers from 1 up
# (2, 3, … with at most a couple missing), is set smaller than the body text or comes under a
# "Notes" heading, the text before it has note marks, and it ends a page: what follows is a new
# chapter on a new page, never more of the same page's body text. A numbered list inside a chapter
# (a small-print quotation, a list of points) is followed by body text on the same page and stays.
# Unnumbered blocks of the same size between entries are entries running on; the label above each
# chapter's notes in a back-of-book section ("Chapter 3", then 1, 2, …) is part of it too.

_NOTE_NUMBER = re.compile(r"^\s*[(\[]?(\d{1,3})(?!\d)[.)\]]?\s*\S")
_NOTES_HEADING = re.compile(r"^\s*(notes|end\s*notes|footnotes|notes to (the )?(chapter|text)\b.*)\s*$", re.I)


def _note_number(b: _Block) -> int | None:
    m = _NOTE_NUMBER.match(b.full)
    return int(m.group(1)) if m else None


def _endnotes(pages: list[list[_Block]], small: float) -> None:
    seq: list[tuple[int, _Block]] = [(pi, b) for pi, page in enumerate(pages) for b in page
                                     if b.kind in ("body", "footnote")]

    def last_on_page(j: int) -> bool:
        """Nothing but notes follows block j on its page."""
        pi = seq[j][0]
        return all(seq[k][0] != pi or seq[k][1].kind == "footnote" for k in range(j + 1, min(len(seq), j + 40)))

    def run(start: int, loose: bool) -> tuple[int, int]:
        """(end, entries) of the note list whose entry 1 is seq[start]."""
        size = seq[start][1].size
        expect, entries, end, j = 1, 0, start, start
        while j < len(seq):
            b = seq[j][1]
            n = _note_number(b)
            same = abs(b.size - size) <= 0.6
            if same and n is not None and expect <= n <= expect + 2:
                expect, entries, j = n + 1, entries + 1, j + 1
                end = j
            elif (len(b.full) <= 80 and j + 1 < len(seq) and _note_number(seq[j + 1][1]) == 1
                  and abs(seq[j + 1][1].size - size) <= 0.6 and entries >= 3):
                expect, j = 1, j + 1                   # "Chapter 3" over the next chapter's notes
            elif same and not (loose and len(b.full) <= 60 and not b.full.endswith(_SENTENCE_END)):
                j += 1                                 # an entry running on
                if not seq[end - 1][1].full.rstrip().endswith(_SENTENCE_END) or seq[j - 1][0] == seq[end - 1][0]:
                    end = j
            else:
                break
        return end, entries

    since: list[int] = []      # the numbers of the note marks since the last list of notes, in order
    i = 0
    while i < len(seq):
        b = seq[i][1]
        heading = bool(_NOTES_HEADING.match(b.full)) and i + 1 < len(seq) and _note_number(seq[i + 1][1]) == 1
        start = i + 1 if heading else i
        if (heading or since) and _note_number(seq[start][1]) == 1 and (heading or seq[start][1].size <= small):
            end, entries = run(start, loose=heading)
            # The text before the list must point to it: its marks count up 1, 2, 3… to (nearly) the
            # list's last number, and there aren't many more of them than notes. A list of exercises
            # at the end of a chapter has no such marks, whatever "m²" and "x³" its text has. A short
            # chapter's note or two must be exactly its marks.
            climb = 0
            for m in since:
                if m == climb + 1:
                    climb = m
            if entries >= 3:
                fits = climb >= entries * 0.8 and len(since) <= entries * 1.5 + 3
            else:
                fits = since == list(range(1, entries + 1))
            if (heading or fits) and last_on_page(end - 1):
                for _, c in seq[i:end]:
                    c.kind = "endnote"
                i, since = end, []
                continue
        since += b.marks
        i += 1


_ROMAN_FOLIO = re.compile(r"^\s*[ivxlcIVXLC:;.]{2,8}\s+\S|\S\s+[ivxlc]{2,8}\s*$")


def _book_furniture(page: list[_Block], h: float) -> None:
    """One book page of a scanned spread. Its running head is the top line in the margin with the
    folio at one end ("10 Meditations on First Philosophy", "Meditation One 11", "xxii Introduction"
    — an OCR'd roman folio may come out as "X:Xll"), even when the book doesn't repeat it often enough
    for the document-wide test; the same at the foot. Short numbered notes standing outside the text
    column ("AT VIII, 1") are margin references."""
    wide = [b for b in page if b.kind == "body" and len(b.full) >= 60]
    if wide:
        col0, col1 = min(b.x0 for b in wide), max(b.x1 for b in wide)
        for b in page:
            if b.kind == "body" and len(b.full) <= 14 and any(c.isdigit() for c in b.full) \
                    and (b.x1 <= col0 + 2 or b.x0 >= col1 - 2):
                b.kind = "header"
    rest = sorted((b for b in page if b.kind == "body"), key=lambda b: b.top)
    if not rest:
        return
    for b, in_margin in ((rest[0], rest[0].bottom < h * _MARGIN * 1.4),
                         (rest[-1], rest[-1].top > h * (1 - _MARGIN * 1.4))):
        if in_margin and len(b.full) < 80 and (_NUMBERED_HEAD.search(b.full) or _ROMAN_FOLIO.search(b.full)):
            b.kind = "header"


# ------------------------------------------------------------------ extraction

def extract(path: str, first_page: int | None = None, last_page: int | None = None,
            progress: Callable[[str], None] | None = None, with_outline: bool = True,
            slides: bool = False, furniture: str = "print") -> Document:
    """`furniture` says what there is to skip. A "print"ed book or paper has running heads, page
    numbers and footnotes. A document or ebook laid out by us has only its "notes" (lists of endnotes):
    a chapter heading at the top of a page or an often-repeated line is text. A text file or a
    spreadsheet has "none"."""
    doc = fitz.open(path)
    total = doc.page_count
    start = max(1, first_page or 1)
    end = min(total, last_page or total)

    # Bookmarks are cheap to read; without them the heading search needs every page's lines, which
    # are collected here from the same text dict rather than by walking the book a second time.
    outline = _bookmark_outline(doc) if with_outline else []
    want_headings = with_outline and not outline and total >= 4
    heading_lines: dict[int, list] = {}

    pages: list[list[_Block]] = []
    rules: list[float | None] = []
    heights: list[float] = []
    owner: list[int] = []          # the 0-based PDF page each entry of `pages` comes from
    halves: list[bool] = []        # whether that entry is one book page of a two-page spread
    scanned: list[int] = []
    # How far along, for the app's progress arc: pages read so far (picture-only pages don't count,
    # the app reads those afterwards with OCR), ten times a second at most. `scanned` says how many
    # picture-only pages have turned up, so the app can get its OCR ready while the rest is read.
    count = end - start + 1
    unit = "slides" if slides else "pages"
    last_report = 0.0
    for pno in range(start - 1, end):
        if progress:
            now = time.monotonic()
            if now - last_report >= 0.1 or pno == start - 1:
                last_report = now
                done = pno - start + 1
                progress(f"Reading page {pno + 1} of {end}…", done=done - len(scanned), total=count, unit=unit,
                         scanned=len(scanned))
        page = doc[pno]
        try:
            d = _page_dict(page)
        except Exception:  # noqa: BLE001
            d = None
        if with_outline and pno < _HEADING_PAGES:
            try:
                heading_lines[pno] = _chapter_lines(page, d) if d is not None else []
            except Exception:  # noqa: BLE001
                heading_lines[pno] = []
        try:
            gutter = _spread_gutter(d, page.rect) if d is not None else None
        except Exception:  # noqa: BLE001
            gutter = None
        # A two-page spread is read as two pages, left then right; anything else as itself.
        if gutter is None:
            parts = [(d, None)]
        else:
            left, right = _spread_halves(d, gutter)
            parts = [(left, (page.rect.x0, gutter)), (right, (gutter, page.rect.x1))]
        found = False
        drawings = None
        for part, half in parts:
            try:
                blocks = _read_blocks(part, margin_numbers=half is not None) if part is not None else []
            except Exception:  # noqa: BLE001 — a malformed page shouldn't sink the whole book
                blocks = []
            found = found or bool(blocks)
            if blocks and half is not None and drawings is None:
                try:
                    drawings = page.get_drawings()
                except Exception:  # noqa: BLE001
                    drawings = []
            pages.append(blocks)
            rules.append(_note_rule(page, half, drawings) if blocks else None)
            heights.append(page.rect.height)
            owner.append(pno)
            halves.append(half is not None)
        if not found:
            try:
                if page.get_images():
                    scanned.append(pno + 1)
            except Exception:  # noqa: BLE001
                pass
    if progress:
        progress("Finding chapters…" if with_outline else "Finishing up…", done=count - len(scanned), total=count, unit=unit,
                 scanned=len(scanned))
    glyphs = _Glyphs([b.full for blocks in pages for b in blocks])
    for blocks in pages:
        for b in blocks:
            b.text, b.full = glyphs.fix(b.text), glyphs.fix(b.full)
    for lines in heading_lines.values():
        for line in lines:
            line.text = glyphs.fix(line.text)
    if furniture != "none":
        _classify(pages, rules, heights, halves, slides, furniture == "notes")

    # Tables, figure axes and math soup are never worth reading; page numbers fail that test but are
    # kept in the literal reading.
    def keep(b: _Block, text: str) -> bool:
        return bool(text) and (b.kind == "page_number" or not _is_noise(text))
    clean_pages: list[list[str]] = [[] for _ in range(start - 1, end)]
    full_pages: list[list[str]] = [[] for _ in range(start - 1, end)]
    for pno, blocks in zip(owner, pages):
        clean_pages[pno - start + 1] += [b.text for b in blocks if b.kind == "body" and keep(b, b.text)]
        full_pages[pno - start + 1] += [b.full for b in blocks if keep(b, b.full)]

    source = "bookmarks" if outline else "none"
    if want_headings:
        outline = _heading_outline(doc, progress, heading_lines)
        source = "headings" if outline else "none"
    elif outline:
        try:
            listed = [(s.level, s.title, s.first) for s in outline]
            filled = chapters.fill_bookmarks(_chapter_pages(doc, progress, heading_lines), listed)
            if len(filled) > len(listed):
                outline = _close_sections(filled, doc.page_count)
        except Exception:  # noqa: BLE001 — extra chapters are a nicety; the bookmarks stand
            pass
    for section in outline:
        section.title = glyphs.fix(section.title)
    doc.close()
    # Pages outside a requested range are simply empty, so page numbers stay 1:1 with the file.
    pad_before, pad_after = [[] for _ in range(start - 1)], [[] for _ in range(end, total)]
    return Document(name=os.path.basename(path), path=path, pages=total,
                    page_blocks=pad_before + clean_pages + pad_after,
                    page_blocks_all=[[] for _ in range(start - 1)] + full_pages + [[] for _ in range(end, total)],
                    outline=outline, outline_source=source, scanned_pages=scanned)
