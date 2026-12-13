"""Finding a book's chapters when it has no (usable) bookmarks.

Books say where their chapters are in different ways, so several kinds of evidence are read, best first:

  contents   a contents page. Its links give the pages directly; without links, each title is looked
             for further on, as a heading, in the order listed. Numbering, "Part …", indent and type
             give the levels.
  numbering  headings that count: "Chapter 1, 2, 3", "1 … 2 … 3", "IV.", "1:1 … 2:1 …". A count that
             starts again under each larger heading is a chapter level under that heading.
  type       failing both, lines set larger than the text, grouped by size.
  openings   failing all that, a short line at the same sunk height on page after page.

A contents page often stops at parts or books (a Bible lists its books, not their chapters), so
numbering is also used to fill in under whatever the other evidence found.

The rule throughout: a chapter never goes under another chapter. Something is nested only when the
book itself says it is part of the other (a number like 2.1, a Part, a count that starts again).

`find` returns (level, title, page) entries, pages 1-based, in reading order.
"""
from __future__ import annotations

import re
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
from dataclasses import dataclass, field, replace
from typing import Callable

_WS = re.compile(r"\s+")
_MAX_CANDIDATES = 200
_DOTS = re.compile(r"(?:\s?[.·•…_]){4,}")
_MAX_ENTRIES = 3000
_MAX_LINE = 160

Entry = tuple[int, str, int]            # level, title, page (1-based)
Position = tuple[int, float]            # page (0-based), height on it


@dataclass(slots=True)
class Line:
    page: int           # 0-based
    size: float
    bold: bool          # mostly bold
    text: str
    x: float            # left edge and top, as fractions of the page
    y: float
    bottom: float
    right: float = 1.0
    lead: bool = False  # starts in bold (a verse or paragraph number)
    mono: bool = False  # set in a typewriter face (a listing, not the book's text)
    col: int = 0        # 1 in the right-hand column of a two-column page

    @property
    def at(self) -> Position:
        """Where it comes in reading order."""
        return self.page, self.y + self.col


def _is_bold(span: dict) -> bool:
    return "bold" in span.get("font", "").lower() or bool(span.get("flags", 0) & 16)


_MONO = re.compile(r"mono|courier|consol|cmtt|typewriter|menlo", re.I)


def _set_columns(lines: list[Line]) -> None:
    long = [l for l in lines if len(l.text) > 20]
    left = sum(1 for l in long if l.x < 0.3 and l.right <= 0.52)
    right = sum(1 for l in long if l.x >= 0.48)
    across = sum(1 for l in long if l.x < 0.42 and l.right > 0.6)
    if left >= 8 and right >= 8 and across <= 0.2 * (left + right):
        for l in lines:
            if l.x >= 0.48:
                l.col = 1


def page_lines(pno: int, d: dict, width: float, height: float, turn: tuple | None = None) -> list[Line]:
    """The non-empty lines of a page's text dict, in the PDF's own block order. `turn` is the matrix
    of a rotated page (text boxes come unrotated; everything here is as the page is seen)."""
    out: list[Line] = []
    for block in sorted(d.get("blocks", []), key=lambda b: b.get("number", 0)):
        for line in block.get("lines", []):
            spans = [s for s in line.get("spans", []) if s.get("text", "").strip()]
            if not spans:
                continue
            text = _WS.sub(" ", "".join(s["text"] for s in line["spans"] if "text" in s)).strip()
            text = _DOTS.sub(" ....", text)        # long dot leaders must not crowd out the page number
            # The size and weight most of the line is set in, so one note mark or drop cap doesn't decide.
            sizes: Counter = Counter()
            heavy = total = 0
            for s in spans:
                n = len(s["text"].strip())
                sizes[round(s["size"], 1)] += n
                total += n
                heavy += n if _is_bold(s) else 0
            if len(sizes) == 2:
                big, small = max(sizes), min(sizes)
                caps = "".join(s["text"] for s in spans if round(s["size"], 1) == small).strip()
                if 0.65 * big <= small <= 0.9 * big and caps.isupper() \
                        and all(c.isalpha() or c in " '’.,&-" for c in caps):
                    sizes = Counter({big: 1})       # "P" + "SALM": small capitals
            x0, y0, x1, y1 = line.get("bbox") or spans[0]["bbox"]
            if turn is not None:
                a, b, c, e, f, g = turn
                xs = (a * x0 + c * y0 + f, a * x1 + c * y1 + f)
                ys = (b * x0 + e * y0 + g, b * x1 + e * y1 + g)
                x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
            out.append(Line(pno, sizes.most_common(1)[0][0], heavy * 2 > total, text[:_MAX_LINE],
                            x0 / (width or 1), y0 / (height or 1), y1 / (height or 1), x1 / (width or 1),
                            _is_bold(spans[0]),
                            bool(_MONO.search(max(spans, key=lambda s: len(s["text"])).get("font", "")))))
    return out


# ------------------------------------------------------------------ words

_WORD_NUMBERS = {w: i for i, w in enumerate(
    "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen "
    "seventeen eighteen nineteen twenty".split(), 1)}
for _tens, _v in (("twenty", 20), ("thirty", 30), ("forty", 40), ("fifty", 50), ("sixty", 60)):
    _WORD_NUMBERS[_tens] = _v
    for _i, _u in enumerate("one two three four five six seven eight nine".split(), 1):
        _WORD_NUMBERS[f"{_tens}-{_u}"] = _WORD_NUMBERS[f"{_tens} {_u}"] = _v + _i

_ROMAN = r"(?=[ivxlc]+\b)c{0,3}(?:xc|xl|l?x{0,3})(?:ix|iv|v?i{0,3})"
_WORDS = "|".join(sorted(_WORD_NUMBERS, key=len, reverse=True))
_NUM = rf"(?:\d{{1,4}}|{_ROMAN}|(?:{_WORDS}))"

# What a heading may call itself before its number. The first kind are chapters whatever else the
# book counts; the second are chapters only when nothing of the first kind is there.
_CHAPTER_WORDS = ("chapter", "verse", "lesson", "lecture", "psalm", "canto", "sermon", "letter")
_OTHER_WORDS = ("article", "section", "session", "module", "study", "act", "scene", "day", "week", "step", "tale", "story",
                "experiment", "lab", "unit")
_ABOVE_CHAPTERS = ("part", "book", "volume")
_KEYWORDS = ("chapter", "chap", "lesson", "lecture", "psalm", "canto", "sermon", "letter", "volume", "part", "book",
             *_OTHER_WORDS)
# "Chapter 3", "CHAPTER III.", "Part Two: …" — but not "Section 1.2".
_KEYWORD_LINE = re.compile(rf"^({'|'.join(_KEYWORDS)})\.?\s*({_NUM})(?!\w|\.\w)\s*[:.\-–—|]?\s*(.*)$", re.I)
_VERSE_LINE = re.compile(r"^(\d{1,3}):1(?!\d)\s*(.*)$")                      # "3:1 Now the serpent…"
_LATER_VERSE = re.compile(r"^\d{1,3}:(?:[2-9]|1\d)\s+\S")
_PLAIN_VERSE = re.compile(r"^\d{1,3}:1\s+\S")
_NUMBERED_LINE = re.compile(r"^(\d{1,3})\s*[.):]?\s+([A-Z“\"'‘(].*)$")
_ROMAN_LINE = re.compile(rf"^({_ROMAN})\s*[.):]\s+([A-Z“\"'‘(].*)$", re.I)
_BARE_NUMBER = re.compile(rf"^({_NUM})\.?$", re.I)

_MATTER = re.compile(
    r"^(introduction|preface|foreword|prologue|epilogue|afterword|conclusion|appendix|appendices|index|"
    r"glossary|bibliography|references|works cited|(end)?notes|acknowledg\w*|abbreviations|contents|"
    r"table of contents|about the authors?|a note on|further reading|suggested reading|reading group|answers to|"
    r"list of (abbreviations|symbols)|(select(ed)?|general|subject|author|name) (bibliography|index)|"
    r"(sources|credits|coda)$)\b", re.I)
_MATTER_PHRASE = re.compile(r"^(a note on|answers to|reading group|suggested reading|further reading|works cited|"
                            r"table of contents|about the|list of|sources|credits|coda|select|general|subject|author|name)", re.I)
# What may follow the word: "Appendix A", "Index of Names", "Preface to the Second Edition" — but not
# "Introduction to Heat", "Notes from the Field" or "Index Funds and Savings".
_MATTER_TAIL = re.compile(r"^\s*($|[:.\-–—(,&]|(?i:and) (?i:further|sources|references|notes|index|bibliography|acknowledg)|[A-Z0-9]{1,3}\b|(?i:of) (?i:names|subjects|authors|terms|symbols|"
                          r"places|scripture|references|abbreviations|illustrations)\b|(?i:to the) \w+ (?i:edition|series|volume|"
                          r"translation)\b)")
_CLOSING = re.compile(r"^(appendix|appendices|index|glossary|bibliography|references|works cited|(end)?notes|about the|"
                      r"answers|credits|list of|(select(ed)?|general|subject|author|name) (bibliography|index))\b", re.I)
# Divisions that stand between chapters without a number, as a whole line.
_DIVISION = re.compile(r"^(prologue|interlude|intermission|epilogue|coda|postscript|author[’']?s note)"
                       r"(\s*[:.\-–—]\s*.{0,60}|\s+([ivx]{1,4}|\d{1,2}|one|two|three))?$", re.I)
# A number set in its own column beside the title it belongs to.
_LABEL = re.compile(rf"^(((chapter|part|book|unit|appendix|lesson|lab)\s*)?(\d{{1,3}}(\.\d{{1,3}}){{0,3}}|{_ROMAN}|[A-H](\.\d{{1,2}})?)\.?"
                    rf"|(chapter|part|book|unit|lesson)\s+({_WORDS}))$", re.I)
_DOTTED = re.compile(r"^[*†‡]?\s?(?:[A-H]|\d{1,3})((?:\.\d{1,3}){1,3})(?![\d])")
_NUMBER_FIRST = re.compile(r"^(\d{1,3}[.):]?|ch\.?\s*\d{1,3}[.):]?)\s", re.I)
_LETTERED = re.compile(r"^([A-H])\.?\s+[A-Z]")
_CONTENTS_HEAD = re.compile(   # (or a running head: "viii Contents")
    r"^((\d{1,4}|[ivxl]{1,7})\s+)?(brief |detailed |table of )?contents( in brief| in detail)?(\s+(\d{1,4}|[ivxl]{1,7}))?\.?$", re.I)
_LISTED = r"(list of )?(figures|tables|illustrations|plates|maps)"
_LIST_OF = re.compile(rf"^{_LISTED}((,| and| &) {_LISTED})*$", re.I)
_CAPTION_ROW = re.compile(r"^(fig(ure)?\.?|table|plate)\s*\d", re.I)
_LEADER = re.compile(r"^(.*?)(?:\s*(?:[.·•…_]\s?){2,}\s*|\s+)(\d{1,4}|(?=[ivxl]+$)[ivxl]{1,7})$", re.I)
_DOT_LEADER = re.compile(r"(?:[.·•…_]\s?){2,}\s*[A-Z]{0,2}-?(\d{1,4}|[ivxlIVXL]{1,7})$")
_HYPHEN_PAGE = re.compile(r"(?:^|\s)([A-Z]{1,2})-\d{1,4}$")
# Page numbers of back matter: "A1", "C-1", "I-12". After a title, only with dots or a hyphen
# ("Vitamin B12" is a title).
_BACK_PAGE = re.compile(r"^(.*?)(?:\s*(?:[.·•…_]\s?){2,}\s*[A-Z]{1,2}-?\d{1,4}|\s+[A-Z]{1,2}-\d{1,4})$")
_LONE_BACK_PAGE = re.compile(r"^([A-Z]{1,3}|[A-Z][a-z])-?\d{1,4}$")
_COUNTED = re.compile(r"^(?!page\b)[^\W\d_]{2,}\.? \d{1,4}\.?$", re.I)     # "Law 7", "January 12"
_JUST_NUMBER = re.compile(rf"^[\s\-–—.·•…]*(\d{{1,4}}|{_ROMAN})?[\s\-–—.·•…]*$", re.I)


_RUNS_ON = ("-", ",", ":", "&", " and", " of", " the", " for", " their", " its", " a", " an", " to", " in", " on",
            " with", " from", " his", " her", " your", " our")


def _is_matter(title: str) -> bool:
    m = _MATTER.match(title)
    return bool(m and (_MATTER_PHRASE.match(title) or _MATTER_TAIL.match(title[m.end():])))


def _leading(text: str) -> int | None:
    """The number a row starts with."""
    m = re.match(r"^(?:ch(?:apter)?\.?\s*)?(\d{1,4})\b", text, re.I)
    return int(m.group(1)) if m else None


def _number(s: str) -> int | None:
    s = s.lower()
    if s.isdigit():
        return int(s)
    if s in _WORD_NUMBERS:
        return _WORD_NUMBERS[s]
    total, prev = 0, 0
    for ch in reversed(s):
        v = {"i": 1, "v": 5, "x": 10, "l": 50, "c": 100}.get(ch)
        if v is None:
            return None
        total, prev = total - v if v < prev else total + v, max(prev, v)
    return total or None


def norm(s: str) -> str:
    return re.sub(r"[\W_]+", "", s.lower())


def _unnumbered(s: str) -> str:
    """A title without its "Chapter 3:", "3." or "III." in front, so both ways of writing it match."""
    s = re.sub(rf"^\s*({'|'.join(_KEYWORDS)})\.?\s*{_NUM}(?!\w|\.\w)\s*[:.\-–—|]?\s*", "", s, flags=re.I)
    return norm(re.sub(rf"^\s*(\d{{1,3}}|{_ROMAN})\s*[.):]\s+|^\s*\d{{1,3}}\s+", "", s, flags=re.I))


def _key(title: str) -> str:
    """What tells two titles apart: the name, or for a bare "Part Two" or "Psalm 9" the word and number."""
    if name := _unnumbered(title):
        return name
    if m := _KEYWORD_LINE.match(title):
        return f"{m.group(1).lower()}#{_number(m.group(2))}"
    return norm(title)


def _word(title: str) -> str | None:
    m = _KEYWORD_LINE.match(title)
    return m.group(1).lower() if m else None


# ------------------------------------------------------------------ the book as a whole

_NEAR_EDGE = (0.08, 0.92)       # where any line repeated with other numbers is a header or footer
_MARGIN = (0.15, 0.88)          # further in, only the very same words are


def _sans_folio(text: str) -> str:
    """A header without the page number at its start or end ("142 The River" but not "Day 17")."""
    text = re.sub(r"^\d{1,4}\s+(?=\D)", "", text.lower())
    m = re.search(r"\s+\d{1,4}$", text)
    if m and not re.search(rf"\b({'|'.join(_KEYWORDS)})$", text[:m.start()]):
        text = text[:m.start()]
    return text


class Book:
    """Every page's lines, with what is needed to tell a heading from everything else."""

    def __init__(self, pages: list[list[Line]]) -> None:
        sizes: Counter = Counter()
        listings: Counter = Counter()
        for lines in pages:
            for l in lines:
                (listings if l.mono else sizes)[round(l.size * 2) / 2] += len(l.text)
        # A program listing is one small size of typewriter face; a whole book or deck set in one
        # comes in several sizes, and is the text.
        if listings and (not sizes or listings.most_common(1)[0][1] < 0.9 * sum(listings.values())
                         or listings.most_common(1)[0][0] >= sizes.most_common(1)[0][0]):
            sizes += listings
        self.body = sizes.most_common(1)[0][0] if sizes else 0.0
        # The sizes roman chapter numbers are set in: a lone "I" or "V" of that size is one of them.
        self._romans = {round(l.size) for lines in pages for l in lines if l.size >= 1.8 * self.body
                        and len(l.text) > 1 and re.fullmatch(_ROMAN, l.text.rstrip("."), re.I)}
        self.pages = [self._without_drop_caps(lines) for lines in pages]
        self.total = len(pages)
        for lines in self.pages:
            _set_columns(lines)
        self._named: dict[int, list] = {}
        self._rows: dict[int, tuple] = {}
        self._bare: dict[str, list[int]] = defaultdict(list)
        self._versed: bool | None = None

        steps: list[float] = []
        for lines in self.pages[:: max(1, self.total // 60)]:
            steps += [b.y - a.y for a, b in zip(lines, lines[1:])
                      if abs(a.size - self.body) < 0.6 and abs(b.size - self.body) < 0.6 and 0 < b.y - a.y < 0.1]
        self.step = sorted(steps)[len(steps) // 2] if steps else 0.022      # from one line of text to the next

        # Running heads and feet.
        loose: dict[str, set[int]] = defaultdict(set)
        strict: dict[tuple, set[int]] = defaultdict(set)
        self._exact: dict[str, set[int]] = defaultdict(set)
        for lines in self.pages:
            for l in lines:
                if l.y < _MARGIN[0] or l.bottom > _MARGIN[1]:
                    strict[_sans_folio(l.text), round(l.y * 100)].add(l.page)
                    self._exact[l.text].add(l.page)
                    if l.y < _NEAR_EDGE[0] or l.bottom > _NEAR_EDGE[1]:
                        loose[re.sub(r"\d+", "#", l.text.lower())].add(l.page)

        # A running head is on page after page (or every other one). "Chapter 6" at the top of the page
        # where each chapter opens reads alike too, but those pages are far apart.
        def repeats(found: set[int]) -> bool:
            return len(found) >= max(4, self.total // 100) and \
                sum(1 for p in found if p + 1 in found or p + 2 in found) >= 0.5 * len(found)

        self._loose = {k for k, v in loose.items() if repeats(v)}
        self._strict = {k for k, v in strict.items() if len(norm(k[0])) >= 3 and repeats(v)}
        self._index: tuple[dict, dict] | None = None
        self._words: list[list[str]] | None = None
        self._tops: dict[int, list[float]] = {}
        self.midway: set[tuple[str, int]] = set()   # entries `find` listed that start partway down a page

    def _without_drop_caps(self, lines: list[Line]) -> list[Line]:
        """A big first letter is part of its paragraph, not a heading (or a roman numeral)."""
        def drop_cap(l: Line) -> bool:
            letter = l.text.strip("“\"'‘ ")
            if letter in ("I", "V", "X") and round(l.size) in self._romans:
                return False
            return len(letter) == 1 and letter.isalpha() and l.size >= 1.8 * self.body and any(
                abs(o.size - self.body) < 1 and o.x >= l.right - 0.02 and o.y < l.bottom and o.bottom > l.y
                for o in lines)

        return [l for l in lines if not drop_cap(l)]

    def _one_of_a_count(self, l: Line) -> bool:
        """"Law 7" or "Chapter 12" set large, in words that aren't on the neighbouring pages too."""
        if l.size < self.body + 0.9 or not (_KEYWORD_LINE.match(l.text) or _COUNTED.match(l.text)):
            return False
        pages = self._exact.get(l.text, ())
        return sum(1 for p in pages if p + 1 in pages or p + 2 in pages) < 0.5 * max(1, len(pages))

    def running(self, l: Line) -> bool:
        if l.y >= _MARGIN[0] and l.bottom <= _MARGIN[1]:
            return False
        near = (l.y < _NEAR_EDGE[0] or l.bottom > _NEAR_EDGE[1]) and re.sub(r"\d+", "#", l.text.lower()) in self._loose
        return (near or (_sans_folio(l.text), round(l.y * 100)) in self._strict) and not self._one_of_a_count(l)

    def heading_like(self, l: Line) -> bool:
        return l.size >= self.body + 0.9 or (l.bold and l.size >= self.body - 0.2)

    def isolated(self, l: Line) -> bool:
        """Whether a line stands by itself: space above and below, nothing beside it."""
        tops = self._tops.get(l.page)
        if tops is None:
            tops = self._tops[l.page] = sorted(o.y for o in self.pages[l.page] if not self.running(o))
        reach = 0.5 * (l.bottom - l.y)
        lo, hi = bisect_right(tops, l.y - reach), bisect_left(tops, l.y + reach)
        if hi - lo > 1:
            return False
        above = l.y - tops[lo - 1] if lo else 1.0
        below = tops[hi] - l.y if hi < len(tops) else 1.0
        return above >= 1.7 * self.step and below >= 1.4 * self.step

    def position(self, page: int, title: str) -> Position:
        """Where on its page a listed title stands (the top, if it can't be told)."""
        whole, name = norm(title), _unnumbered(title)
        if 0 <= page < self.total:
            if (named := self._named.get(page)) is None:
                named = self._named[page] = [(l, norm(l.text), _unnumbered(l.text))
                                             for l in self.pages[page] if not self.running(l)]
            for l, t, bare in named:
                if t and (t == whole or (len(t) >= 4 and whole.startswith(t)) or (name and bare == name)):
                    return l.at
        return page, 0.0

    def rows(self, page: int) -> tuple[list[float], list[Line]]:
        """A page's lines from the top down, and their tops, to find what is at a height quickly."""
        if (found := self._rows.get(page)) is None:
            ordered = sorted(self.pages[page], key=lambda l: l.y)
            found = self._rows[page] = ([l.y for l in ordered], ordered)
        return found

    def versed(self) -> bool:
        """Verses are numbered "3:2", "3:3" through the book, so a plain "3:1" opens a chapter."""
        if self._versed is None:
            self._versed = sum(1 for lines in self.pages for l in lines if _LATER_VERSE.match(l.text)) >= 20
        return self._versed

    def words(self) -> list[list[str]]:
        """Each page's lines, bare of spacing and punctuation."""
        if self._words is None:
            self._words = [[k for l in page if len(k := norm(l.text)) >= 4] for page in self.pages]
        return self._words

    def index(self) -> tuple[dict, dict]:
        """Every line that could head something, by its words: text → (pages as a heading, pages plain)."""
        if self._index is None:
            index: dict[str, tuple[list, list]] = defaultdict(lambda: ([], []))
            short: dict[str, tuple[list, list]] = defaultdict(lambda: ([], []))
            for p, page in enumerate(self.pages):
                lines = [l for l in page if not self.running(l)]
                for i, l in enumerate(lines):
                    strong = self.heading_like(l)
                    if not strong and l.y > 0.25:
                        continue
                    texts = [l.text]
                    if i + 1 < len(lines):
                        keyword = _KEYWORD_LINE.match(l.text)
                        if keyword or abs(lines[i + 1].size - l.size) < 0.6:    # a heading on two lines
                            texts.append(f"{l.text} {lines[i + 1].text}")
                        if keyword:                                             # "Chapter 2" / "The Flood"
                            texts.append(lines[i + 1].text)
                    if strong and (bare := _unnumbered(l.text)) and bare != norm(l.text):
                        self._bare[bare].append(p)
                    for t in texts:
                        if key := norm(t):
                            index[key][0 if strong else 1].append(p)
                            if len(key) >= 14:
                                short[key[:14]][0 if strong else 1].append(p)
            self._index = index, short
        return self._index


# ------------------------------------------------------------------ contents pages

@dataclass
class _Entry:
    title: str
    page: int | None        # 0-based page it points to
    line: Line              # its first line on the contents page
    printed: int | None = None
    level: int = 1


def _strip_leader(text: str) -> tuple[str, int | None]:
    if back := _BACK_PAGE.match(text):
        return back.group(1).rstrip(" .·•…_"), None
    m = _LEADER.match(text)
    # ("Chapters 1 – 4" ends in the end of a range, not a page.)
    if m and re.search(r"[^\W\d_]", m.group(1)) and not m.group(1).rstrip().endswith(("-", "–", "—")):
        n = m.group(2)
        return m.group(1).rstrip(" .·•…_"), int(n) if n.isdigit() else None
    return text, None


def _is_contents_page(book: Book, p: int) -> bool:
    page = book.pages[p]
    for i, l in enumerate(page[:10]):
        if l.size > book.body + 1:                  # "Table / of / Contents", one word to a line
            for k in (2, 3):
                if _CONTENTS_HEAD.match(" ".join(x.text for x in page[i:i + k])):
                    return True
    # At the start of the page's text, or (some PDFs store the heading last) at its top.
    first = page[:10] + sorted(page, key=lambda l: l.y)[:6]
    if any(_CONTENTS_HEAD.match(l.text) for l in first):
        return True
    return any(l.text.lower() == "content" for l in first) and \
        sum(1 for l in page if _JUST_NUMBER.match(l.text) or _strip_leader(l.text)[1] is not None) >= 5


def _contents_pages(book: Book, links: Callable[[int], list]) -> list[list[int]]:
    """Runs of pages that list the book's parts: they start at a "Contents" heading or at a page dense
    with links into the book, and go on while the pages still read as a list."""
    front = min(book.total, max(40, book.total // 8))
    runs: list[list[int]] = []
    p = 0
    while p < front:
        if not _is_contents_page(book, p) and not _link_dense(book, p, links, 8):
            p += 1
            continue
        run = [p]
        q = p + 1
        while q < min(book.total, p + 60) and book.pages[q] and _reads_as_list(book, q, links):
            run.append(q)
            q += 1
        runs.append(run)
        p = q
    return runs


def _covered(book: Book, p: int, link: tuple) -> list[Line]:
    """The lines a link lies over. One that covers only a page number stands for the title beside it."""
    x0, y0, x1, y1 = link[:4]
    tops, ordered = book.rows(p)
    near = ordered[bisect_left(tops, y0 - 0.1):bisect_left(tops, y1)]
    row = [l for l in near if min(l.bottom, y1) - max(l.y, y0) > 0.5 * (l.bottom - l.y) and not book.running(l)]
    words = [l for l in row if not _JUST_NUMBER.match(l.text)]
    under = [l for l in words if min(l.right, x1) - max(l.x, x0) > 0.5 * min(l.right - l.x, x1 - x0)]
    if under:
        return under
    left = [l for l in words if l.x < x0]
    # (A link over a figure in running text is a note mark or a cross-reference, not a title.)
    return [max(left, key=lambda l: l.x)] if left and x0 > 0.6 else []


def _link_dense(book: Book, p: int, links: Callable[[int], list], least: int) -> bool:
    """Whether links make up much of the page, as on a contents page (rather than note marks and
    cross-references in a page of text)."""
    found = links(p)
    if len(found) < least:
        return False
    titles: set[int] = set()
    for link in found:
        if link[2] - link[0] >= 0.04:
            titles.update(id(l) for l in _covered(book, p, link)
                          if link[0] <= l.x + 0.05 or min(l.right, link[2]) - max(l.x, link[0]) >= 0.5 * (l.right - l.x))
    lines = sum(1 for l in book.pages[p] if not book.running(l) and not _JUST_NUMBER.match(l.text))
    return len(titles) >= max(3, least // 2) and len(titles) >= 0.45 * lines


def _reads_as_list(book: Book, p: int, links: Callable[[int], list]) -> bool:
    lines = [l for l in book.pages[p] if not book.running(l)]
    if not lines:
        return False
    if any(l.size >= 2.2 * book.body and not _CONTENTS_HEAD.match(l.text) and not _LIST_OF.match(l.text)
           and re.search(r"[^\W\d_]{3}", l.text) for l in lines[:4]):
        return False                    # a new part of the front matter, with its own title
    if _link_dense(book, p, links, 4):
        return True
    if any(_CONTENTS_HEAD.match(l.text) or _LIST_OF.match(l.text) for l in lines[:4]):
        return True
    numbered = sum(1 for l in lines if _strip_leader(l.text)[1] is not None or _JUST_NUMBER.match(l.text))
    if numbered >= 0.5 * len(lines):
        return True
    # A list without page numbers: short lines that don't run on as sentences, in the body's type or
    # smaller (a page of big type is a title page or an opening).
    proseless = sum(1 for l in lines if len(l.text) <= 60 and not l.text.rstrip().endswith((".", ",", ";", ":")))
    return len(lines) >= 8 and proseless >= 0.9 * len(lines) and max(l.size for l in lines) <= book.body + 1.5


@dataclass
class _Building:
    """A contents entry being put together from its lines: number, title (perhaps wrapped), page."""
    parts: list[str]
    first: Line
    last: Line
    target: int | None
    printed: int | None = None
    closed: bool = False
    by_column: bool = False     # its page number stood in a column of its own
    labelled: bool = False      # so far only its number
    numbered: bool = False      # its number came first, on its own
    titled: Line | None = None  # the first line of the title beside that number

    def takes(self, l: Line, target: int | None, paged: bool, sibling: bool, printed: int | None,
              page_beside: bool, full: bool) -> bool:
        if target is not None and self.target is not None and target != self.target:
            return False
        if abs(l.y - self.last.y) < 0.008 and l.page == self.last.page and l.x > self.first.x:
            return not (self.by_column and l.x > self.last.right)     # the same row, before its page
        # Line boxes are far taller than the type in some fonts, so lines are spaced by their tops.
        height, step = self.last.bottom - self.last.y, l.y - self.last.y
        if l.page != self.last.page:
            return False
        connects = l.text[0].islower() or self.last.text.rstrip().lower().endswith(_RUNS_ON)
        alike = abs(l.size - self.last.size) < 0.6 and l.bold == self.last.bold
        tight = 0 < step < max(0.022, 1.25 * height)
        if self.closed and not (self.labelled and printed is None):
            # The page number sat beside the first of two lines.
            return (paged and printed is None and not page_beside and connects and alike and tight
                    and -0.01 < l.x - self.last.x < 0.06 and not _starts_numbered(l.text))
        if self.labelled:
            # "CHAPTER 3" over its title; but "PART ONE" over a list of chapters stands by itself,
            # and a number only takes a title that doesn't start to the left of it.
            if not 0 < step < height + 0.02 or (not _word(self.parts[0]) and l.x < self.first.x - 0.01):
                return False
            return not (sibling and _word(self.parts[0]) in _ABOVE_CHAPTERS)
        hanging = l.x > self.first.x + 0.01
        # (An indented "Section 86" is the end of a title; a numbered row is the next one.)
        if l.x < self.first.x - 0.01 or _DOTTED.match(l.text) or (not hanging and _KEYWORD_LINE.match(l.text)):
            return False
        # In the title's column under a number of its own, a line that starts with one is the title still.
        column = self.numbered and self.last is not self.first and abs(l.x - self.last.x) < 0.005
        if _NUMBER_FIRST.match(l.text) and not column:
            # "…and Their / 12 Great Families", unless it is simply the next number.
            here = _leading(self.parts[0])
            if not ((connects and (here is None or _leading(l.text) != here + 1)) or (here is None and full)):
                return False
        if not (tight and abs(l.size - self.last.size) < 0.6):
            return False
        linked = target is not None and target == self.target
        # A numbered entry still waiting for its page runs on in the title's column.
        if self.numbered and self.printed is None and self.last is not self.first and l.bold == self.last.bold \
                and abs(l.x - self.last.x) < 0.005 and (linked or paged):
            return True
        if linked and self.numbered and self.printed is None and self.last is not self.first \
                and _word(self.parts[0]) not in _ABOVE_CHAPTERS:
            return True                             # "CHAPTER 2  CLOSED LOOP / CONTROL"
        # "10 DYNAMICS / OF ROTATIONAL MOTION …… 303"
        if paged and self.printed is None and hanging and alike and page_beside and _NUMBER_FIRST.match(self.first.text):
            return True
        if linked:
            # A title that runs on, not the next row that happens to point to the same page
            # ("Holding On" and "Morning Light" are two poems).
            sure = l.text[0].islower() or self.last.text.rstrip().lower().endswith(_RUNS_ON[:8])
            return sure or (alike and (full or self.last.right >= 0.75 or len(self.last.text) >= 38)) \
                or (alike and paged and self.printed is None and not page_beside)
        return paged and (connects or len(self.last.text) >= 22)


def _starts_numbered(text: str) -> bool:
    return bool(_NUMBER_FIRST.match(text) or _DOTTED.match(text) or _KEYWORD_LINE.match(text))


def _column_order(lines: list[Line]) -> list[Line]:
    """Reading order: down the left column and then the right one when a page has two, and along each
    row from left to right (a number and its title needn't share a baseline)."""
    texts = [l for l in lines if not _JUST_NUMBER.match(l.text)]
    right = [l.x for l in texts if l.x >= 0.48]
    two = len(right) >= 0.3 * len(texts) and any(l.x < 0.3 for l in texts)
    if not two and len(right) >= 2 and any(l.x < 0.3 for l in texts):
        # A short second column: nothing crosses the gutter.
        cut = min(right) - 0.02
        two = all(l.right <= cut + 0.01 or l.x >= cut for l in texts)
    gutter = min(right) - 0.02 if two else 2.0

    heights = sorted(l.bottom - l.y for l in lines)
    usual = heights[len(heights) // 2] if heights else 0.0

    def tall(l: Line) -> bool:
        return l.bottom - l.y > 1.6 * usual and bool(_JUST_NUMBER.match(l.text) or _LABEL.match(l.text))

    out: list[Line] = []
    row: list[Line] = []
    for l in sorted(lines, key=lambda l: (l.x >= gutter, l.y, l.x)):
        if row:
            first = row[0]
            reach = 0.5 * min(first.bottom - first.y, l.bottom - l.y)
            if (l.x >= gutter) != (first.x >= gutter) or tall(l) or tall(first) \
                    or abs((l.y + l.bottom) - (first.y + first.bottom)) / 2 >= reach:
                out += sorted(row, key=lambda r: r.x)
                row = []
        row.append(l)
    return out + sorted(row, key=lambda r: r.x)


def _style(l: Line) -> tuple:
    return round(l.size), l.bold, round(l.x, 2)


def _page_beside(lines: list[Line], l: Line) -> bool:
    """Whether a page number stands in its own column on this line's row."""
    row = [o for o in lines if o is not l and abs(o.y - l.y) < 0.012 and o.x >= l.right - 0.005]
    if not row:
        return False
    o = min(row, key=lambda o: o.x)         # (not the next column's number across the page)
    return bool((_JUST_NUMBER.match(o.text) or _LONE_BACK_PAGE.match(o.text)) and re.search(r"\w", o.text))


def _has_page(lines: list[Line], l: Line) -> bool:
    return _strip_leader(l.text)[1] is not None or _page_beside(lines, l)


def _is_sibling(lines: list[Line], i: int) -> bool:
    """Whether line `i`, under a "Part" heading, is the first of a list rather than the part's name:
    more rows are set just like it before the next Part."""
    this = lines[i]
    numbered = bool(_NUMBER_FIRST.match(this.text))        # "Basics" isn't one of "1 Parts", "2 Joints"
    if not numbered and i + 1 < len(lines) and lines[i + 1].y - this.y > 0.008 \
            and (_NUMBER_FIRST.match(lines[i + 1].text) or _LABEL.match(lines[i + 1].text)):
        return False                                      # numbered chapters follow: this is the name
    for l in lines[i + 1:i + 40]:
        if _word(l.text) in _ABOVE_CHAPTERS or _MATTER.match(l.text):
            return False
        centred = abs(_centre(l) - _centre(this)) < 0.02 and abs(l.x - this.x) > 0.012
        alike = _style(l) == _style(this) or (centred and (round(l.size), l.bold) == (round(this.size), this.bold))
        if alike and not _JUST_NUMBER.match(l.text) and bool(_NUMBER_FIRST.match(l.text)) == numbered \
                and not any(_LABEL.match(o.text) and abs(o.y - l.y) < 0.008 and o.x < l.x for o in lines):
            if _has_page(lines, l):
                return _has_page(lines, this)
            return not (0 < i < len(lines) - 1 and 0 < this.y - lines[i - 1].y < 0.85 * (lines[i + 1].y - this.y))
    return False


def _margins(lines: list[Line], everything: list[Line], paged: bool) -> dict[int, float]:
    """How much further in one side's pages are set than the other's (mirrored margins)."""
    sides: dict[int, list[float]] = defaultdict(list)
    for l in lines:
        sides[l.page % 2].append(l.x)
    if len(sides) < 2:
        return {}
    near, far = sorted(sides, key=lambda k: min(sides[k]))
    shift = min(sides[far]) - min(sides[near])

    def agree(by: float) -> int:
        return sum(1 for x in sides[far] if any(abs(x - by - y) < 0.006 for y in sides[near]))

    if shift <= 0.005 or agree(shift) <= agree(0.0):
        return {}
    if paged:       # sections alone on one side look shifted too: the far edge must have moved as well
        right = {side: max((l.right for l in everything if l.page % 2 == side), default=0.0) for side in (near, far)}
        if abs(right[far] - right[near] - shift) > 0.012:
            return {}
    return {far: shift}


def _folio(l: Line) -> bool:
    """A contents page's own page number."""
    if not _JUST_NUMBER.match(l.text):
        return False
    if l.y < 0.07 or l.bottom > 0.93:
        return True
    return not any(c.isdigit() for c in l.text) and (l.y < 0.12 or l.bottom > 0.9)


def _contents_entries(book: Book, run: list[int], links: Callable[[int], list]) -> list[_Entry]:
    pages: list[tuple[list[Line], dict[int, int]]] = []
    for p in run:
        # (A number at the very top or bottom is the page's own, unless a title stands beside it.)
        every = book.pages[p]
        beside = lambda l: _JUST_NUMBER.match(l.text) and any(
            o is not l and abs(o.y - l.y) < 0.008 and not _JUST_NUMBER.match(o.text) and not book.running(o)
            for o in every)
        lines = [l for l in every if (not book.running(l) and not _folio(l)) or beside(l)]
        if p == run[0]:         # stray words above the heading aren't entries
            head = next((l for l in lines if _CONTENTS_HEAD.match(l.text) and l.y < 0.4), None)
            if head is not None:
                lines = [l for l in lines if l.bottom > head.y]
        targets: dict[int, int] = {}
        for link in sorted(links(p), key=lambda k: k[0] - k[2]):       # the link over a title first
            if 0 <= link[4] < book.total:
                for l in _covered(book, p, link):
                    targets.setdefault(id(l), link[4])
        pages.append((_column_order(lines), targets))
    everything = [l for lines, _ in pages for l in lines]
    numbers = sum(1 for l in everything if _JUST_NUMBER.match(l.text) or _strip_leader(l.text)[1] is not None)
    paged = numbers >= 0.25 * sum(1 for l in everything if _JUST_NUMBER.match(l.text) or not _LABEL.match(l.text))

    # A number after a space is a page number only where the list writes them that way; elsewhere it
    # belongs to the title ("Apollo 8", "World War II", "Flying the F-16").
    titles = [l.text for l in everything if not _JUST_NUMBER.match(l.text) and not _LABEL.match(l.text)]
    inline = sum(1 for t in titles if (m := _LEADER.match(t)) and (m.group(2).isdigit() or m.group(2).islower())) \
        >= 0.35 * len(titles)
    numbered_names: dict[str, list[int]] = defaultdict(list)
    for t, n in map(_strip_leader, titles):
        if n is not None:
            numbered_names[t.lower()].append(n)
    counted = {t for t, ns in numbered_names.items()
               if len(ns) >= 3 and 2 * sum(1 for a, b in zip(ns, ns[1:]) if b == a + 1) >= len(ns) - 1}
    prefixes = Counter(m.group(1) for t in titles if (m := _HYPHEN_PAGE.search(t)))

    built: list[_Building] = []
    cur: _Building | None = None
    skipping = False            # inside a list of figures or tables
    for lines, targets in pages:
        for i, l in enumerate(lines):
            text, target = l.text, targets.get(id(l))
            if _CONTENTS_HEAD.match(text) or text.lower() == "content":
                skipping = False
                continue
            # A heading over such a list, not the contents' own line pointing to it.
            if _LIST_OF.match(text) and target is None and (l.y < 0.25 or l.size >= book.body + 1.5) \
                    and not any(o is not l and abs(o.y - l.y) < 0.008 and _JUST_NUMBER.match(o.text) for o in lines):
                skipping, cur = True, None
                continue
            if skipping:
                continue
            label = bool(_LABEL.match(text))
            number = bool(_JUST_NUMBER.match(text) or _LONE_BACK_PAGE.match(text))
            if number or label:
                # A number to the right of the title is its page; one that starts a row numbers what follows.
                digits = text.strip(" .·•…-–—")
                beside = cur is not None and l.page == cur.last.page and abs(l.y - cur.last.y) < 0.012 \
                    and l.x >= cur.last.right - 0.005 and (number or digits.isdigit())
                after = cur is not None and (not cur.labelled or _word(cur.parts[0])) and l.x > cur.first.x + 0.08 \
                    and -0.01 < l.y - cur.last.y < 0.03 and (digits.isdigit() or number)
                if beside or after:
                    if digits.isdigit() and (cur.printed is None or (beside and not cur.by_column)):
                        cur.printed = int(digits)
                    cur.closed = True
                    cur.by_column = cur.by_column or beside
                    cur.target = cur.target if cur.target is not None else target
                elif label:
                    cur = _Building([text], l, l, target, labelled=True, numbered=True)
                    built.append(cur)
                continue
            beside_page = _page_beside(lines, l)
            title, printed = _strip_leader(text)
            if title != text and not _DOT_LEADER.search(text):
                m = _LEADER.match(text)
                hyphen = _HYPHEN_PAGE.search(text)
                flush = any(o is not l and _JUST_NUMBER.match(o.text) and re.search(r"\d", o.text)
                            and abs(o.right - l.right) < 0.006 for o in lines)
                own = (not inline and not flush) or beside_page or (m and m.group(2).isupper() and not m.group(2).isdigit()) \
                    or title.lower() in counted or (hyphen and prefixes[hyphen.group(1)] < 2)
                if own:
                    title, printed = text, None
            if title.strip(" .:").lower() in _KEYWORDS:           # "Chapter 12": the number is its own
                title, printed = text, None
            stripped = title != text
            sibling = bool(cur and cur.labelled and _word(cur.parts[0]) in _ABOVE_CHAPTERS) and _is_sibling(lines, i)
            # "Epilogue" after a run of bare "Chapter N" rows isn't the last one's name.
            stray = bool(cur and cur.labelled and (_word(cur.parts[0]) or abs(l.y - cur.last.y) > 0.008) and len(built) > 1 and built[-2].labelled
                         and (_DIVISION.match(title) or _MATTER.match(title)))
            full = False
            if cur is not None and not cur.labelled and l.page == cur.last.page:
                # Whether the line above fills its column, so this one is where it ran out of room.
                rights = [o.right for o in lines if o is not cur.last and abs(o.x - cur.first.x) < 0.05
                          and not _JUST_NUMBER.match(o.text)]
                edge = max(rights, default=1.0)
                word = (l.right - l.x) * (len(l.text.split()[0]) + 1) / max(1, len(l.text))
                full = edge - cur.first.x >= 0.25 and cur.last.right + word > edge + 0.005 \
                    and sum(1 for r in rights if edge - r < 0.01) >= 2
            page_beside = beside_page or printed is not None
            if cur is not None and not stray and cur.takes(l, target, paged, sibling, printed, page_beside, full):
                cur.parts.append(title)
                if cur.labelled:
                    cur.titled = l
                cur.last, cur.labelled = l, False
            else:
                cur = _Building([title], l, l, target)
                built.append(cur)
            if cur.target is None:
                cur.target = target
            if stripped:
                cur.closed = True
                cur.printed = printed if printed is not None else cur.printed
    # Numbers that start the rows but leap upward are page numbers, not chapter numbers.
    leads = [_leading(b.parts[0]) for b in built if b.numbered and len(b.parts) > 1]
    if len(leads) >= max(5, 0.8 * sum(1 for b in built if b.numbered)) and None not in leads and leads == sorted(leads) \
            and leads[-1] <= book.total and sorted(y - x for x, y in zip(leads, leads[1:]))[len(leads) // 2] >= 3:
        for b in built:
            if b.numbered and len(b.parts) > 1:
                b.printed = b.printed if b.printed is not None else _leading(b.parts[0])
                b.parts, b.numbered = b.parts[1:], False
    # A row with no page where every other has one: the number its title ends in is the page, if it
    # falls between its neighbours' ("3 FLOODS AND DROUGHTS 15").
    if paged:
        for before, b, after in zip(built, built[1:], built[2:]):
            tail = re.search(r"\s(\d{1,4})$", b.parts[-1])
            if tail and b.printed is None and before.printed is not None and after.printed is not None \
                    and before.printed <= int(tail.group(1)) <= after.printed:
                b.parts[-1], b.printed, b.closed = b.parts[-1][:tail.start()], int(tail.group(1)), True
    # Left and right pages have different margins: line their indents up.
    margin = _margins([b.first for b in built], everything, paged)
    out = []
    for b in built:
        title = " ".join(b.parts).strip(" .·•…_")
        if _KEYWORD_LINE.match(title) and (dash := re.search(r"\.\s?[—·]|—", title)) and dash.start() >= 8:
            title = title[:dash.start()].strip(" .")      # "CHAPTER I. THE MILL.—Synopsis…"
        # A lone number column is nothing; "Chapter Four" alone is an entry.
        if b.labelled and not _word(title):
            continue
        if len(norm(title)) >= 2 and re.search(r"[^\W\d_]", title) and not _CAPTION_ROW.match(title):
            shift = margin.get(b.first.page % 2, 0.0)
            # (Numbers may be set flush right: the titles beside them are what line up.)
            at = b.titled if b.titled is not None and not _DOTTED.match(title) else b.first
            line = replace(b.first, x=at.x - shift, right=at.right - shift)
            out.append(_Entry(title, b.target, line, b.printed))
    return out


def _resolve(book: Book, entries: list[_Entry], run: list[int]) -> list[_Entry]:
    """Gives every entry its page: from its link where the links are good, and otherwise by finding
    the title further on or by the printed page number. Those that can't be placed are dropped."""
    linked = [e for e in entries if e.page is not None]
    if len({e.page for e in linked}) >= 4 and len(linked) >= 0.5 * len(entries) and _covers(book, [e.page for e in linked]):
        offsets = Counter(e.page - e.printed for e in linked if e.printed is not None)
        offset = offsets.most_common(1)[0][0] if offsets and offsets.most_common(1)[0][1] >= 3 else None
        anchors = [(i, e.page - e.printed) for i, e in enumerate(entries) if e.page is not None and e.printed is not None]
        places = [i for i, _ in anchors]

        def offset_at(i: int) -> int | None:
            """Printed numbers can slip against the pages part way through a book: ask the neighbours."""
            k = bisect_left(places, i)
            near = Counter(o for _, o in anchors[max(0, k - 3):k + 3]).most_common(1)
            return near[0][0] if near and near[0][1] >= 3 else offset

        following = [None] * len(entries)
        after = None
        for i in range(len(entries) - 1, -1, -1):
            following[i] = after
            if entries[i].page is not None:
                after = entries[i].page
        previous = 0
        for i, e in enumerate(entries):
            want = None
            local = offset_at(i) if e.printed is not None else None
            if local is not None and 0 <= e.printed + local < book.total:
                want = e.printed + local
            limit = following[i] if following[i] is not None and following[i] >= previous else book.total - 1
            if e.page is None:
                e.page = want if want is not None else _search(book, e, previous, max(limit, previous), set(run))
            elif want is not None and abs(want - e.page) > 2 and (not previous <= e.page <= limit or e.page <= run[-1]):
                e.page = want           # a mislinked entry: out of order, and its printed number disagrees
            if e.page is not None:
                previous = e.page
    else:
        _locate(book, entries, run[-1] + 1, _copies(book, run))
    # A "Part" with no heading of its own starts where its first chapter does.
    after = None
    for e in reversed(entries):
        if e.page is None and _word(e.title) in _ABOVE_CHAPTERS:
            e.page = after
        after = e.page if e.page is not None else after
    return [e for e in entries if e.page is not None]


def _search(book: Book, e: _Entry, first: int, last: int, skip: set[int]) -> int | None:
    best = None
    for k in {norm(e.title), _unnumbered(e.title)}:
        index = book.index()[0]
        if len(k) < 4 or (k not in index and k not in book._bare):
            continue
        headed = sorted(set(index[k][0] if k in index else ()) | set(book._bare.get(k, ())))
        for p in headed[bisect_left(headed, first):]:
            if p > last or (best is not None and p >= best):
                break
            if p not in skip:
                best = p
                break
    return best


def _candidates(book: Book, e: _Entry, after: int) -> dict[int, float]:
    """The pages on which a listed title could begin, and how much each looks like its heading."""
    index, short = book.index()
    keys = [norm(e.title)] if _word(e.title) in _ABOVE_CHAPTERS else [norm(e.title), _unnumbered(e.title)]
    pages: dict[int, float] = {}

    def add(found: tuple[list, list] | None) -> None:
        for worth, listed in zip((3.0, 1.0), found or ()):
            for p in listed[bisect_left(listed, after):][:_MAX_CANDIDATES]:
                pages[p] = max(worth, pages.get(p, 0.0))

    for k in keys:                                          # with its number, and without
        if len(k) >= 2:
            add(index.get(k))
    if not pages and len(keys[0]) >= 14:                    # cut short in the list, or on the page
        add(short.get(keys[0][:14]))
    if not pages and ":" in e.title and len(k := norm(e.title.split(":")[0])) >= 7:
        add((index[k][0], ()) if k in index else None)      # "Postscript: …" headed just "Postscript"
    return pages


def _announced(book: Book, title: str, page: int) -> bool:
    """Whether a page ends with the "Chapter 24" of a chapter whose name is over the leaf."""
    m = _KEYWORD_LINE.match(title) or _NUMBER_FIRST.match(title)
    if page < 0 or not m:
        return False
    number = _number(m.group(2) if m.re is _KEYWORD_LINE else title.split()[0].rstrip(".):"))
    return any(l.y > 0.8 and (k := _KEYWORD_LINE.match(l.text)) and not k.group(3).strip()
               and _number(k.group(2)) == number for l in book.pages[page][-3:])


def _in_order(options: list[dict[int, float]], total: int) -> list[int | None]:
    """Picks a page for as many entries as it can, none before the one listed above it. Taking the
    best such run over the whole list means one stray match can't carry everything after it away."""
    crowd = Counter(p for pages in options for p in pages)
    listing = Counter(p for pages in options for p, worth in pages.items() if worth < 3)
    tree: list[tuple] = [(0.0, 0, None)] * (total + 2)     # best run ending at or before a page
    for i, pages in enumerate(options):
        chosen = []
        for p, worth in pages.items():
            if worth < 3 and listing[p] > 4:
                continue
            if crowd[p] > 3:                                # a page that names many of them is a list
                worth *= 3 / crowd[p]
            best, k = (0.0, 0, None), p + 1
            while k:
                if tree[k][:2] > best[:2]:
                    best = tree[k]
                k &= k - 1
            chosen.append((best[0] + worth, -p, (i, p, best[2])))
        for node in chosen:
            k = 1 - node[1]
            while k < len(tree):
                if node[:2] > tree[k][:2]:
                    tree[k] = node
                k += k & -k
    best = (0.0, 0, None)
    for node in tree:
        if node[:2] > best[:2]:
            best = node
    out: list[int | None] = [None] * len(options)
    link = best[2]
    while link:
        i, p, link = link
        out[i] = p
    return out


def _copies(book: Book, run: list[int]) -> set[int]:
    """Later pages that are the contents list shown again (an agenda slide before each section)."""
    listed = {k for p in run for l in book.pages[p] if len(k := norm(l.text)) >= 4}
    out = set()
    for p, words in enumerate(book.words()[run[-1] + 1:], run[-1] + 1):
        if len(words) >= 4 and sum(1 for k in words if k in listed) >= 0.8 * len(words):
            out.add(p)
    return out


def _locate(book: Book, entries: list[_Entry], after: int, skip: set[int]) -> None:
    """Finds where each listed title begins: the pages on which they appear as headings, taken in the
    order listed. Printed page numbers, once a few matches give their offset, place the rest."""
    options = [{p: worth for p, worth in _candidates(book, e, after).items() if p not in skip} for e in entries]
    for e, pages in zip(entries, options):
        if e.page is not None and after <= e.page < book.total and e.page not in skip:
            pages[e.page] = 4.0                             # its link, even where most rows have none
        e.page = None
    pages = _in_order(options, book.total)
    hits: list[tuple[_Entry, int]] = []
    for e, page in zip(entries, pages):
        if page is not None:
            if _announced(book, e.title, page - 1):
                page -= 1
            e.page = page
            if e.printed is not None:
                hits.append((e, page - e.printed))
    if hits:
        offset, n = Counter(o for _, o in hits).most_common(1)[0]
        if n >= 3:
            order = {id(e): i for i, e in enumerate(entries)}
            anchors = sorted((order[id(e)], o) for e, o in hits)
            places = [i for i, _ in anchors]
            for i, e in enumerate(entries):
                if e.printed is None:
                    continue
                k = bisect_left(places, i)
                near = Counter(o for _, o in anchors[max(0, k - 3):k + 3]).most_common(1)
                local = near[0][0] if near[0][1] >= 3 else offset
                want = e.printed + local
                if after <= want < book.total and (e.page is None or (abs(e.page - want) > 2 and local == offset
                                                                     and near[0][1] >= 5)):
                    e.page = want


def _clusters(values: list[float], gap: float) -> list[float]:
    out: list[float] = []
    for v in sorted(values):
        if not out or v - out[-1] > gap:
            out.append(v)
    return out


def _centred(entries: list[_Entry]) -> bool:
    """A centred list: the middles agree while both edges wander."""
    if len(entries) < 3:
        return False
    middles = [(e.line.x + e.line.right) / 2 for e in entries]
    middle = sorted(middles)[len(middles) // 2]
    agree = sum(1 for m in middles if abs(m - middle) < 0.02)
    lefts, rights = [e.line.x for e in entries], [e.line.right for e in entries]
    return agree >= 0.8 * len(entries) and max(lefts) - min(lefts) > 0.03 and max(rights) - min(rights) > 0.03


def _levels_from_numbers(entries: list[_Entry], depths: list[int]) -> None:
    """"2" then "2.1" then "2.1.1": the numbers say what is inside what."""
    dotted = [e.line for e, d in zip(entries, depths) if d]
    styles = {_style(l) for l in dotted}
    leftmost = min(l.x for l in dotted)
    largest = max(round(l.size) for l in dotted)
    bold = any(l.bold for l in dotted)
    letters = {e.title[0] for e, d in zip(entries, depths) if d and e.title[0].isalpha()}
    # Where the chapter rows themselves start.
    chapter_left = min((e.line.x for e, d in zip(entries, depths) if not d and _starts_numbered(e.title)),
                       default=leftmost)
    first_dotted = next(i for i, d in enumerate(depths) if d)
    level = appendix = 1
    chapter_rows = [i for i, (e, d) in enumerate(zip(entries, depths)) if not d and _starts_numbered(e.title)]
    first_chapter = chapter_rows[0] if chapter_rows else first_dotted
    last_dotted = max(i for i, d in enumerate(depths) if d)
    repeated = {k for k, n in Counter(norm(e.title) for e in entries).items() if n > 1}

    def own_chapter(i: int) -> bool:
        """Whether a row stands between a chapter's line and that chapter's numbered sections."""
        k = bisect_left(chapter_rows, i) - 1
        after = next((e for e, d in zip(entries[i + 1:], depths[i + 1:]) if d), None)
        if k < 0 or after is None:
            return False
        number = _leading(entries[chapter_rows[k]].title)
        return number is not None and _leading(after.title) == number

    for i, (e, d) in enumerate(zip(entries, depths)):
        lettered = _LETTERED.match(e.title)
        if d:
            e.level = min(3, d)
        elif _KEYWORD_LINE.match(e.title) or _NUMBER_FIRST.match(e.title):
            e.level = 1
        elif _is_matter(e.title):
            # A chapter's own "Introduction" or "References" is set in with its sections.
            apart = i < first_chapter or e.line.x <= chapter_left + 0.006 or round(e.line.size) > largest \
                or (e.line.bold and not bold) or (i > last_dotted and norm(e.title) not in repeated
                                                  and all(_is_matter(o.title) for o in entries[i:]))
            e.level = 2 if own_chapter(i) else 1 if apart else max(2, level)
        elif lettered and (lettered.group(1) in letters or appendix > 1 and lettered.group(1) > "A"
                           and _style(e.line) not in styles):
            e.level, appendix = 1, 2
        elif _style(e.line) not in styles and (e.line.x < leftmost - 0.005 or round(e.line.size) > largest
                                               or (e.line.bold and not bold)):
            e.level = 1                 # set like a chapter, not like a section
        else:
            e.level = level             # an unnumbered line belongs with what is around it
        level = e.level
    # Appendices A, B, C … after the last numbered chapter stand beside the chapters.
    last = max((i for i, (e, d) in enumerate(zip(entries, depths)) if d and e.title[0].isdigit()), default=None)
    if last is not None:
        run = [e for e, d in zip(entries[last + 1:], depths[last + 1:]) if not d and _LETTERED.match(e.title)]
        if [e.title[0] for e in run[:2]] == ["A", "B"]:
            for e in run:
                e.level = 1


def _levels_from_layout(entries: list[_Entry]) -> None:
    """By indent, else by type."""
    if not _centred(entries):
        # A second column repeats the first one's indents, shifted across.
        x = {id(e): e.line.x for e in entries}
        left = [v for v in x.values() if v < 0.42]
        right = [v for v in x.values() if v >= 0.48]
        if left and len(right) >= 0.25 * len(entries):
            shift = min(right) - min(left)
            x = {k: (v - shift if v >= 0.48 else v) for k, v in x.items()}
        # Indents, counted only where several entries share one.
        xs = _clusters(list(x.values()), 0.012)
        column = {k: max(i for i, v in enumerate(xs) if value >= v - 1e-9) for k, value in x.items()}
        counts = Counter(column.values())
        common = [i for i in sorted(counts) if counts[i] >= max(2, len(entries) // 25)]
        if 2 <= len(common) <= 4:
            for e in entries:
                e.level = min(3, 1 + sum(1 for c in common[1:] if column[id(e)] >= c))
            return
    used = Counter((round(e.line.size), e.line.bold) for e in entries)
    styles = sorted((s for s, n in used.items() if n >= max(2, len(entries) // 25)), reverse=True)
    if styles:          # (however rare, a style larger than all of those is the top: two Parts)
        styles = sorted((s for s in used if s > styles[0]), reverse=True)[:1] + styles
    level = 1
    for e in entries:
        style = (round(e.line.size), e.line.bold)
        if len(styles) not in (2, 3):
            e.level = 1
            continue
        if style in styles:
            level = 1 + styles.index(style)
        e.level = level                     # (an odd row goes with the one before it)


def _place_parts(entries: list[_Entry]) -> None:
    """Parts (and books) go on top, whatever their indent or type: chapters come under them."""
    words = [_word(e.title) for e in entries]
    above = [w if w in _ABOVE_CHAPTERS else None for w in words]
    if sum(1 for w in above if w) < 2:
        return
    kinds = {w for w in above if w}
    rank = {w: 1 for w in kinds}
    if "part" in kinds and len(kinds) > 1:
        rank["part"] = 2                        # parts within books or volumes
    # A title that comes back again and again ("References") closes each chapter, not the book.
    repeated = {k for k, n in Counter(norm(e.title) for e in entries).items() if n > 1}
    centred = _centred(entries)

    def apart(e: _Entry) -> bool:
        return (_is_matter(e.title) or bool(_DIVISION.match(e.title))) and norm(e.title) not in repeated

    start = 0
    while start < len(entries):
        if above[start] is None:
            if _is_matter(entries[start].title):
                entries[start].level = 1                    # front matter before the first part
            start += 1
            continue
        end = start + 1
        while end < len(entries) and above[end] is None:
            end += 1
        part = entries[start]
        part.level = rank[above[start]]
        inside = entries[start + 1:end]
        # The matter that closes a stretch of chapters stands outside the Part; matter that chapters
        # follow (a Part's own "Introduction") belongs to it.
        keep = len(inside)
        while keep and apart(inside[keep - 1]):
            keep -= 1
        inside, outside = inside[:keep], inside[keep:]
        lists: list[_Entry] = []        # an appendix or index, with what is listed under it
        chapter = min((e.level for e in inside if not _is_matter(e.title)), default=None)
        for k, e in enumerate(inside):
            # "Appendix" or "Index" with lists of their own under them: the Part ends where they begin.
            if k and _CLOSING.match(e.title) and _is_matter(e.title) and (chapter is None or e.level <= chapter) \
                    and not any(_NUMBER_FIRST.match(o.title) or _KEYWORD_LINE.match(o.title) for o in inside[k + 1:]):
                inside, lists = inside[:k], inside[k:]
                break
        if end == len(entries) and inside and not centred and inside[0].line.x > part.line.x + 0.012:
            # After the last part: what stands no further in than the Part itself, following chapters
            # that do, is outside it too.
            for k, e in enumerate(inside):
                if e.line.x <= part.line.x + 0.012 and not _starts_numbered(e.title):
                    inside, outside = inside[:k], inside[k:] + outside
                    break
        shift = 0
        if inside:
            chapter = min((e.level for e in inside if not _is_matter(e.title)), default=min(e.level for e in inside))
            shift = max(0, part.level + 1 - chapter)
            for e in inside:
                e.level = min(3, e.level + shift)
        for e in lists:
            e.level = 1 if _is_matter(e.title) else min(3, e.level + shift)
        for e in outside:
            e.level = 1
        start = end


def _level_counts(entries: list[_Entry]) -> None:
    """"9" and "10" are alike however their figures make them start (right-aligned numbers)."""
    runs: list[list[_Entry]] = []
    last: tuple | None = None
    for e in entries:
        n = None if _DOTTED.match(e.title) else _leading(e.title)
        if n is None:
            continue
        kind = _word(e.title)
        if last and n == last[0] + 1 and kind == last[1] and (e.level == last[2] or len(str(n)) != len(str(last[0]))):
            runs[-1].append(e)
        else:
            runs.append([e])
        last = n, kind, e.level
    for run in runs:
        level = min(e.level for e in run)
        for e in run:
            e.level = level


def _entry_levels(entries: list[_Entry]) -> None:
    if not entries:
        return
    depths = [(m.group(1).count(".") + 1 if (m := _DOTTED.match(e.title)) else 0) for e in entries]
    if sum(1 for d in depths if d) >= max(3, 0.25 * len(entries)):
        _levels_from_numbers(entries, depths)
    else:
        _levels_from_layout(entries)
    _level_counts(entries)
    _place_parts(entries)


def _overflow(book: Book, listed: list[_Entry], run: list[int]) -> list[_Entry]:
    """The last few lines of a contents list without page numbers, on the page after it."""
    p = run[-1] + 1
    if not listed or p >= book.total or any(e.printed is not None for e in listed[-5:]):
        return []
    model = listed[-1].line
    index = book.index()[0]
    out: list[_Entry] = []
    for l in book.pages[p]:
        if abs(l.x - model.x) > 0.01 or abs(l.size - model.size) > 0.4 or l.bold != model.bold or len(l.text) > 60:
            break
        headed = index.get(norm(l.text), ((), ()))[0]
        if not headed or max(headed) <= p:          # it must head something further on
            break
        out.append(_Entry(l.text, None, l))
    return out


def _from_contents(book: Book, runs: list[list[int]], links: Callable[[int], list]) -> list[Entry]:
    # Runs that call themselves the contents are believed before any others.
    titled = [r for r in runs if _is_contents_page(book, r[0])]
    best: list[_Entry] = []
    best_titled = False
    for run in titled + [r for r in runs if r not in titled]:
        listed = _contents_entries(book, run, links)
        listed += _overflow(book, listed, run)
        if len(listed) < 3:
            continue
        count = len(listed)
        found = _resolve(book, listed, run)
        spread = sorted(e.page for e in found)
        spread = spread[len(spread) // 10: len(spread) - len(spread) // 10]     # one stray link isn't coverage
        if len(found) < max(3, 0.55 * count) or not _covers(book, spread) \
                or len({e.page for e in found}) < max(3, 0.4 * len(found)):     # piled on a few pages
            continue
        # A brief list and a detailed one: take the one that says more.
        if len(found) > len(best) and (run in titled or not best_titled):
            best, best_titled = found, run in titled
    seen: set[tuple[int, str]] = set()
    best = [e for e in best if not ((k := (e.page, _key(e.title))) in seen or seen.add(k))]
    _entry_levels(best)
    return [(e.level, e.title, e.page + 1) for e in best]


def _covers(book: Book, pages: list[int]) -> bool:
    return bool(pages) and max(pages) - min(pages) >= 0.35 * book.total


# ------------------------------------------------------------------ headings that count

@dataclass
class _Mark:
    n: int
    title: str
    line: Line
    nth: int = 0                        # which line of its page it is
    of: int = 0                         # how many lines that page has
    named: bool = False                 # "Chapter 6: Nominative", not just "Chapter 6"
    name_style: tuple | None = None     # how that name is set


@dataclass
class Sequence:
    kind: str               # a keyword, or "verse", "numbered", "roman", "bare" (large), "plain"
    marks: list[_Mark]
    restarts: int           # how often the count starts over
    size: float

    @property
    def pages(self) -> list[int]:
        return [m.line.page for m in self.marks]


def _whole_name(book: Book, lines: list[Line], i: int) -> str:
    """A chapter's name, which may run over two or three lines."""
    name, last = lines[i].text, lines[i]
    for l in lines[i + 1:i + 6]:
        if _KEYWORD_LINE.match(l.text) or _NUMBERED_LINE.match(l.text) or _DOTTED.match(l.text) \
                or abs(l.size - last.size) > 0.4 or l.bold != last.bold or l.size < book.body + 0.9 or len(name) + len(l.text) > 110 \
                or not 0 < l.y - last.y < 2 * (last.bottom - last.y) + 0.01:
            break
        name, last = f"{name} {l.text}", l
    # In a reflowed book a name can break over the page.
    if last is lines[-1] and last.bottom > 0.85 and last.page + 1 < book.total and book.pages[last.page + 1]:
        l = book.pages[last.page + 1][0]
        if abs(l.size - last.size) <= 0.4 and l.bold == last.bold and l.size >= book.body + 0.9 and len(l.text) <= 60:
            name = f"{name} {l.text}"
    return name


def _name_after(book: Book, l: Line, lines: list[Line], i: int) -> tuple[list[Line], int] | None:
    """Where the name of a bare "Chapter 3" is: the next line, or the top of the next page."""
    def fits(o: Line) -> bool:
        return len(o.text) <= 80 and not _KEYWORD_LINE.match(o.text) and not _VERSE_LINE.match(o.text) \
            and not _BARE_NUMBER.match(o.text) and not _NUMBERED_LINE.match(o.text) and not _ROMAN_LINE.match(o.text)

    if i + 1 < len(lines):
        o = lines[i + 1]
        if abs(o.y - l.y) < 0.01 and o.x > l.right and _titled_row(lines, l) and fits(o) and o.text[:1].isupper() \
                and (o.text.isupper() or o.bold or len(o.text) <= 40):
            return lines, i + 1                 # "12  Abide with Me" on one row
        # As large as its number, or smaller but still a heading and directly below.
        below = 0 < o.y - l.y < 2.2 * (l.bottom - l.y) + 0.02 and o.size >= book.body + 0.9
        return (lines, i + 1) if book.heading_like(o) and (o.size >= l.size - 0.2 or below) and fits(o) else None
    p = l.page + 1
    if p < book.total and book.pages[p]:        # "Chapter 3" alone on its page: the name heads the next one
        o = book.pages[p][0]
        if o.size >= max(l.size, book.body + 1.5) and fits(o) and not book.running(o):
            return book.pages[p], 0
    return None


def _titled_row(lines: list[Line], l: Line) -> bool:
    """A number with just a short title beside it on its row, and nothing else."""
    row = [o for o in lines if o is not l and abs(o.y - l.y) < 0.01]
    return len(row) == 1 and row[0].x > l.right and len(row[0].text) <= 60 and not _JUST_NUMBER.match(row[0].text) \
        and not row[0].text.rstrip().endswith((".", ",", ";"))


def _named(book: Book, title: str, l: Line, lines: list[Line], i: int) -> tuple[str, tuple | None]:
    found = _name_after(book, l, lines, i)
    if not found:
        return title, None
    where, j = found
    return f"{title}: {_whole_name(book, where, j)}", (round(where[j].size), where[j].bold)


def _centre(l: Line) -> float:
    return (l.x + l.right) / 2


def _marks(book: Book) -> dict[tuple, list[_Mark]]:
    groups: dict[tuple, list[_Mark]] = defaultdict(list)
    for lines in book.pages:
        for i, l in enumerate(lines):
            text = l.text
            if not text[:1].isalnum() or book.running(l):
                continue
            strong = book.heading_like(l)
            name_style = None
            named = False
            if m := _KEYWORD_LINE.match(text):
                word = m.group(1).lower()
                word = "chapter" if word == "chap" else word
                rest = m.group(3)
                if not strong:
                    # In plain type, "Chapter 3" counts when it stands by itself, heads its page, or is
                    # centred with room above it.
                    centred = 0.42 < _centre(l) < 0.58 and (i == 0 or l.y - lines[i - 1].y > 1.5 * book.step)
                    if len(text) > 60 or not (l.y < 0.3 or book.isolated(l) or centred):
                        continue
                    if rest and ((text.rstrip().endswith((".", ",", ";")) and not centred) or len(rest.split()) > 8):
                        continue
                n = _number(m.group(2))
                title = text
                named = bool(rest)
                if rest and strong:
                    title = _whole_name(book, lines, i)
                if not rest:
                    title, name_style = _named(book, text.rstrip(" .:-–—|"), l, lines, i)
                key = (word, round(l.size), l.bold)
                limit = 5000
            elif (m := _VERSE_LINE.match(text)) and (strong or l.lead or (_PLAIN_VERSE.match(text) and book.versed())):
                n, title, key, limit = int(m.group(1)), f"Chapter {int(m.group(1))}", ("verse", round(l.size), l.bold), 400
            elif strong and (m := _NUMBERED_LINE.match(text)) and len(text) <= 90 and not text.rstrip().endswith((".", ",", ";")):
                n, title, key, limit = int(m.group(1)), text, ("numbered", round(l.size), l.bold), 400
            elif strong and (m := _ROMAN_LINE.match(text)) and len(text) <= 90:
                n, title, key, limit = _number(m.group(1)), text, ("roman", round(l.size), l.bold), 400
            elif m := _BARE_NUMBER.match(text):
                number = m.group(1)
                if l.size >= book.body * 1.5 and 0.04 < l.y < 0.92 \
                        and (l.y < 0.5 or l.size >= book.body * 1.8 or book.isolated(l) or _titled_row(lines, l)):
                    key = ("bare", round(l.size), l.bold)
                elif 0.08 < l.y < 0.88 and (number.isdigit() or number.isupper()) and (book.isolated(l) or _titled_row(lines, l)):
                    key = ("plain", round(l.size), l.bold, round(_centre(l) * 20))
                else:
                    continue
                n, limit = _number(number), 400
                title, name_style = _named(book, number, l, lines, i)
                title = title.replace(": ", ". ", 1) if name_style else f"Chapter {number}"
            else:
                continue
            if n is not None and n < limit:
                groups[key].append(_Mark(n, title, l, i, len(lines), named or name_style is not None, name_style))
    return groups


def _without_lists(marks: list[_Mark]) -> list[_Mark]:
    """Drops headings that stand one straight after another: that is a list of chapters (often printed
    ahead of each part of a big book), not the chapters. A list may run over a page break."""
    def tight(a: _Mark, b: _Mark) -> bool:
        if a.line.page == b.line.page:
            return 0 < b.nth - a.nth <= 2
        return b.line.page == a.line.page + 1 and a.of - a.nth <= 2 and b.nth <= 1

    out: list[_Mark] = []
    i = 0
    while i < len(marks):
        j = i
        while j + 1 < len(marks) and tight(marks[j], marks[j + 1]):
            j += 1
        if j - i < 2:
            out.extend(marks[i:j + 1])
        i = j + 1
    return out


def _prefer_named(book: Book, marks: list[_Mark]) -> list[_Mark]:
    """"Chapter 6" mentioned in a part's overview, then the chapter itself with its name: keep the latter."""
    named: dict[int, list[int]] = defaultdict(list)
    for m in marks:
        if m.named:
            named[m.n].append(m.line.page)
    # Where no number is named twice (one count through the book) any bare mention is just that; where
    # the count starts over in each part, only one near the named chapter is.
    once = all(len(set(v)) == 1 for v in named.values())
    near = book.total if once and len(named) >= 3 else max(40, book.total // 12)
    return [m for m in marks if m.named or not any(abs(p - m.line.page) <= near for p in named.get(m.n, ()))]


def _fill_verses(book: Book, marks: list[_Mark]) -> list[_Mark]:
    """A chapter whose first verse doesn't start a line ("…7:53 they went home, 8:1 but Jesus…")."""
    out: list[_Mark] = []
    for a, b in zip(marks, marks[1:] + [None]):
        out.append(a)
        if b is None or not 1 < b.n - a.n <= 3:
            continue
        page = a.line.page
        for n in range(a.n + 1, b.n):
            pattern = re.compile(rf"(?<![\d:\-–—]){n}:1(?![\d:\-–—])")
            found = next((l for p in range(page, b.line.page + 1) for l in book.pages[p]
                          if pattern.search(l.text) and not book.running(l)), None)
            if found is not None:
                page = found.page
                out.append(_Mark(n, f"Chapter {n}", found))
    return out


def _folios(book: Book, marks: list[_Mark]) -> bool:
    """Numbers that go up page for page, at the edge of the page or with the text running on around
    them, are the page numbers."""
    steps = sum(1 for a, b in zip(marks, marks[1:]) if b.n - a.n == b.line.page - a.line.page)
    if steps < 0.7 * (len(marks) - 1):
        return False
    if sum(1 for m in marks if m.line.y < 0.12 or m.line.y > 0.83) >= 0.7 * len(marks):
        return True
    heights = Counter(round(m.line.y * 50) for m in marks)
    if heights.most_common(1)[0][1] < 0.7 * len(marks):
        return False
    full = sum(1 for m in marks if m.line.page and any(
        o.bottom > 0.8 and abs(o.size - book.body) < 0.6 and len(o.text) > 30 for o in book.pages[m.line.page - 1]))
    return full >= 0.6 * len(marks)


def _merged(groups: dict[tuple, list[_Mark]]) -> dict[tuple, list[_Mark]]:
    """One count set in two sizes (a few chapter headings a little larger) is still one count."""
    words: dict[str, list[tuple]] = defaultdict(list)
    for key in groups:
        if key[0] in _KEYWORDS:
            words[key[0]].append(key)
    for keys in words.values():
        keys.sort(key=lambda k: -len(groups[k]))
        base = keys[0]
        for other in keys[1:]:
            if abs(other[1] - base[1]) > 3 or {m.n for m in groups[base]} & {m.n for m in groups[other]}:
                continue
            both = sorted(groups[base] + groups[other], key=lambda m: m.line.at)
            added = {id(m) for m in groups[other]}
            if all((i == 0 or both[i - 1].n < m.n) and (i + 1 == len(both) or m.n < both[i + 1].n)
                   for i, m in enumerate(both) if id(m) in added):
                groups[base] = both
                del groups[other]
    return groups


def sequences(book: Book, heads: list[tuple[Line, str]] | None = None) -> list[Sequence]:
    """The groups of like-set headings whose numbers really do count up."""
    breaks = sorted(l.at for l, _ in (heads if heads is not None else _large_headings(book)))

    def heading_between(a: _Mark, b: _Mark) -> bool:
        """A heading between `a` and `b` that isn't just `b`'s own."""
        i = bisect_right(breaks, a.line.at)
        return i < len(breaks) and breaks[i] < b.line.at

    out: list[Sequence] = []
    for key, marks in _merged(_marks(book)).items():
        kind = key[0]
        marks = _without_lists(marks)
        if kind not in ("verse", "numbered", "roman", "bare", "plain"):
            marks = _prefer_named(book, marks)
        # A page with many of them is a list of chapters, not the chapters.
        # (Drop-cap numbers can't be a list: short chapters really do crowd a page.)
        if not (kind == "bare" and key[1] >= 1.8 * book.body):
            crowded = {p for p, n in Counter(m.line.page for m in marks).items() if n >= 5}
            if kind in (*_KEYWORDS, "verse"):
                for p in list(crowded):
                    on = [m for m in marks if m.line.page == p]
                    gaps = sorted(b.nth - a.nth - 1 for a, b in zip(on, on[1:]))
                    if gaps[len(gaps) // 2] >= 3 and not _is_contents_page(book, p):
                        crowded.discard(p)          # text stands between them: short chapters
            marks = [m for m in marks if m.line.page not in crowded]
        # One heading repeated straight after itself (a running title that escaped) says nothing new,
        # unless something bigger came between: then it is chapter 1 of the next short book.
        kept: list[_Mark] = []
        for m in marks:
            if not kept or m.n != kept[-1].n or m.line.page - kept[-1].line.page > 30 or heading_between(kept[-1], m):
                kept.append(m)
        marks = kept
        # Two will do for "Part One" and "Part Two" (or two acts).
        pair = len(marks) == 2 and kind in (*_ABOVE_CHAPTERS, "act") and (marks[0].n, marks[1].n) == (1, 2) \
            and key[1] >= book.body + 0.9 and marks[0].line.page != marks[1].line.page
        if not pair and (len(marks) < 3 or len({m.line.page for m in marks}) < 3):
            continue
        strict = kind in ("numbered", "roman", "bare", "plain")
        good = restarts = 0
        for a, b in zip(marks, marks[1:]):
            if b.n == a.n + 1:
                good += 1
            elif b.n in (1, 2) and (b.n < a.n or (b.n == a.n and not strict)):
                good += 1
                restarts += 1
            elif b.n == a.n + 2:
                good += 0.5
        if good < 0.65 * (len(marks) - 1) or (kind in ("bare", "plain") and _folios(book, marks)):
            continue
        if kind == "verse":
            marks = _fill_verses(book, marks)
        out.append(Sequence(kind, marks, restarts, key[1]))
    out.sort(key=lambda s: (s.kind not in _ABOVE_CHAPTERS, -s.size, len(s.marks)))
    return out


def _cover(book: Book, pages: list[int]) -> float:
    return (max(pages) - min(pages)) / max(1, book.total) if pages else 0.0


def _starts_under(outer: Sequence, inner: Sequence) -> bool:
    """Whether `inner` counts from 1 again after each of `outer` (scenes within acts)."""
    if len(outer.marks) >= len(inner.marks) or outer.size < inner.size - 0.5:
        return False
    firsts = [m.line.at for m in inner.marks if m.n == 1]
    bounds = [m.line.at for m in outer.marks] + [(10 ** 9, 0.0)]
    under = sum(1 for a, b in zip(bounds, bounds[1:]) if bisect_left(firsts, a) < bisect_left(firsts, b))
    return under >= 0.6 * len(outer.marks)


@dataclass
class Plan:
    chapters: Sequence | None = None
    above: list[Sequence] = field(default_factory=list)
    items: Sequence | None = None       # numbered items under titled chapters, not the chapters


def _choose(book: Book, seqs: list[Sequence], heads: list[tuple[Line, str]]) -> Plan:
    """Which count is the chapters, and which counts are above them."""
    above = [s for s in seqs if s.kind in _ABOVE_CHAPTERS]
    others = [s for s in seqs if s.kind not in _ABOVE_CHAPTERS]
    # Acts over scenes, units over lessons.
    for outer in [s for s in others if s.kind in ("act", "unit", "module")]:
        if any(_starts_under(outer, inner) for inner in others if inner is not outer and inner.kind in ("scene", "lesson", "chapter")):
            above.append(outer)
            others.remove(outer)
    # The large headings that could themselves be the chapters.
    typed = [(l, t) for l, t in heads if _word(t) not in _ABOVE_CHAPTERS and not _MATTER.match(t)
             and not _DIVISION.match(t)]
    typed_cover = _cover(book, [l.page for l, _ in typed]) if len(typed) >= 3 else 0.0
    items = None

    def sub_items(s: Sequence) -> bool:
        """Numbered points, steps, scenes or stanzas that start over inside bigger things."""
        if s.kind not in ("numbered", "roman", "plain", "step", "section", "experiment", "lab"):
            return False
        if s.size >= book.body + 0.9:
            return False
        if s.restarts >= 2 and (s.restarts > len(s.marks) / 5 or s.pages[-1] - s.pages[0] + 1 < 1.5 * len(s.marks)):
            return True
        return s.restarts >= 1 and typed_cover >= 0.35

    def best(group: list[Sequence]) -> Sequence | None:
        scored = [(len(s.marks) * _cover(book, s.pages), s) for s in group if not sub_items(s)]
        scored = [(v, s) for v, s in scored if v > 0]
        return max(scored, key=lambda x: x[0])[1] if scored else None

    chapter_words = [s for s in others if s.kind in _CHAPTER_WORDS]
    keyworded = [s for s in others if s.kind in _OTHER_WORDS]
    numbered = [s for s in others if s.kind in ("numbered", "roman", "bare")]
    spanning = [s for s in chapter_words if _cover(book, s.pages) >= 0.35]
    # Numbered lists can be far longer than the book has chapters, so a count that calls itself
    # chapters wins whenever it spans the book.
    pick = best([s for s in spanning if s.kind in ("chapter", "verse")]) or best(spanning)
    if pick is None:
        words = keyworded + chapter_words
        pick = best([s for s in words if _cover(book, s.pages) >= 0.35]) \
            or best([s for s in numbered if _cover(book, s.pages) >= 0.35]) \
            or best(words + numbered)
    # A count of letters, days or steps in small type, under chapters set much larger, isn't the chapters.
    if pick is not None and pick.kind in _KEYWORDS and pick.kind not in ("chapter", "verse", "psalm"):
        bigger = best([s for s in numbered if s.size >= pick.size + 1.5 and _cover(book, s.pages) >= 0.35])
        large = [l for l, t in typed if l.size >= pick.size + 1.5 and not _names_a_chapter(pick.marks, l, t)]
        if bigger is not None:
            pick = bigger
        elif len(large) >= 3 and _cover(book, [l.page for l in large]) >= 0.35:
            spots = [m.line.at for m in pick.marks]
            ends = [l.at for l in large[1:]] + [(book.total, 0.0)]
            used = sum(1 for l, end in zip(large, ends) if bisect_left(spots, l.at) < bisect_left(spots, end))
            if not (pick.restarts and used >= 0.7 * len(large)):
                pick = None
    if pick is not None and pick.kind in ("numbered", "roman") and not pick.restarts and pick.size < book.body + 0.9:
        large = [l for l, t in typed if l.size >= pick.size + 1.5 and not _names_a_chapter(pick.marks, l, t)]
        spots = sorted(m.line.at for m in pick.marks)
        ends = [l.at for l in large[1:]] + [(book.total, 0.0)]
        holding = sum(1 for l, end in zip(large, ends) if bisect_left(spots, l.at) < bisect_left(spots, end))
        if len(large) >= 3 and len(pick.marks) >= 2 * len(large) and holding >= 0.7 * len(large) \
                and _cover(book, [l.page for l in large]) >= 0.35:
            items, pick = pick, None                # items running on under the chapters' titles
    if pick is None or _cover(book, pick.pages) < 0.35:
        # Bare numbers in the text's own type: only when nothing larger divides the book.
        plain = best([s for s in others if s.kind == "plain" and _cover(book, s.pages) >= 0.35])
        if plain:
            own = {m.line.at for m in plain.marks}          # its own numbers don't count against it
            rest = [l.page for l, _ in typed if l.at not in own]
            if len(rest) < 3 or _cover(book, rest) < 0.35:
                pick = plain
    return Plan(pick, above, items)


# ------------------------------------------------------------------ type size

def _prose_start(book: Book) -> int:
    """The first page of running text; what is set large before it is the title page's."""
    def prose(lines: list[Line]) -> bool:
        return sum(1 for l in lines if abs(l.size - book.body) < 0.6 and len(l.text) > 40) >= 8

    sample = book.pages[:: max(1, book.total // 40)]
    if sum(1 for lines in sample if prose(lines)) < 0.4 * len(sample):
        return 0                    # slides, forms: a page without prose is nothing unusual
    return next((p for p, lines in enumerate(book.pages[: max(16, book.total // 10)]) if prose(lines)), 0)


_MATHS = re.compile("[\U0001d400-\U0001d7ff∑∫√≤≥≈]")
_BARE_DIVISION = re.compile(r"^(appendix|part|book|index)\s+\w{1,9}\.?$", re.I)


def _large_headings(book: Book, skip: set[int] = frozenset()) -> list[tuple[Line, str]]:
    """Lines set clearly larger than the text, a heading over several lines joined into one."""
    out: list[tuple[Line, str]] = []
    early: list[tuple[Line, str]] = []
    start = _prose_start(book)
    threshold = max(book.body * 1.18, book.body + 1.5)
    for p, lines in enumerate(book.pages):
        if p in skip:
            continue
        found: list[tuple[Line, str]] = []
        prev: Line | None = None
        prose = [o.y for o in lines if abs(o.size - book.body) < 0.6 and len(o.text) > 40]
        for l in lines:
            if l.size < threshold or len(l.text) > 120 or not re.search(r"[^\W\d_]{2}|[IVX]", l.text) \
                    or ("=" in l.text and len(re.findall(r"[^\W\d_]{3,}", l.text)) < 3) or len(_MATHS.findall(l.text)) >= 3 \
                    or _VERSE_LINE.match(l.text) or book.running(l):
                prev = None
                continue
            if prev is not None and abs(prev.size - l.size) < 0.6 and l.y - prev.bottom < 0.03 \
                    and not (_KEYWORD_LINE.match(found[-1][1]) and _KEYWORD_LINE.match(l.text)):
                found[-1] = (found[-1][0], f"{found[-1][1]} {l.text}")
            elif found and _BARE_DIVISION.match(found[-1][1]) and not _KEYWORD_LINE.match(l.text) \
                    and 0 < l.y - found[-1][0].y < 0.15:         # "Appendix A" over its title
                found[-1] = (found[-1][0], f"{found[-1][1].rstrip('.')}: {l.text}")
            else:
                found.append((l, l.text))
            prev = l
        found = [(l, t) for l, t in found if len(t) <= 150 and not (len(t) > 90 and t.endswith("."))]     # prose
        if len(found) > 5:              # a crowded page keeps only what stands far above the rest
            sizes = sorted(l.size for l, _ in found)
            top = [(l, t) for l, t in found if l.size >= 1.4 * sizes[len(sizes) // 2]]
            found = top if len(top) <= 2 else found
        if len(found) <= 5:                     # more is a cover, a list or a poster page
            # (Before the running text starts, only a heading with prose under it, or one that says
            # what it is: the rest is the title page.)
            for l, t in found:
                if p >= start or _KEYWORD_LINE.match(t) or _MATTER.match(t) or sum(1 for y in prose if y > l.y) >= 3:
                    out.append((l, t))
                elif len(found) == 1 and len(lines) <= 2:
                    early.append((l, t))
    # A divider page before the text starts: alone on its page, set like later headings, and not the
    # book's title over again.
    sizes = Counter(round(l.size) for l, _ in out)
    for l, t in early:
        if sizes[round(l.size)] >= 2 and not any(norm(t) in norm(" ".join(o.text for o in book.pages[q]))
                                                 for q in range(start) if q != l.page):
            out.append((l, t))
    out.sort(key=lambda h: h[0].at)
    if not any(t.rstrip(".") == "II" for _, t in out):
        out = [(l, t) for l, t in out if t.rstrip(".") not in ("I", "V", "X")]
    # The same heading again and again is furniture ("Summary", "Exercises"), not a chapter — unless
    # every heading in that type opens a page of its own (songs called "Song").
    freq = Counter(norm(t) for _, t in out)
    style: dict[int, list[bool]] = defaultdict(list)
    for l, t in out:
        style[round(l.size)].append(l.y < 0.25 and all(o.y >= l.y for o in book.pages[l.page]
                                                       if not book.running(o) and not _JUST_NUMBER.match(o.text)))
    pieces = {size for size, opens in style.items() if len(opens) >= 4 and sum(opens) >= 0.9 * len(opens)}
    pieces &= {max(style, default=0)}           # the book's largest headings, not "Exercises" under them
    pages: dict[str, list[int]] = defaultdict(list)
    for l, t in out:
        pages[norm(t)].append(l.page)
    # (On one page after another it is a slide's title carried over.)
    apart = {k for k, ps in pages.items() if all(b - a > 1 for a, b in zip(ps, ps[1:]))}
    return [(l, t) for l, t in out if (freq[norm(t)] < 3 or _KEYWORD_LINE.match(t)
                                       or (round(l.size) in pieces and norm(t) in apart))
            and not _CONTENTS_HEAD.match(t)]


def _from_type(book: Book, heads: list[tuple[Line, str]]) -> list[Entry]:
    if not heads:
        return []
    by_size: dict[int, list[tuple[Line, str]]] = defaultdict(list)
    for l, t in heads:
        by_size[round(l.size)].append((l, t))
    levels: list[list[tuple[Line, str]]] = []
    taken: list[tuple[Line, str]] = []
    for size in sorted(by_size, reverse=True):
        group = by_size[size]
        if not levels:
            taken += group
            if len(taken) >= 3 and _covers(book, [l.page for l, _ in taken]):
                levels.append(taken)
                taken = []
            continue
        # Many headings in one size are subheads, unless each opens its own page: poems, daily readings.
        pieces = sum(1 for l, _ in group if l.y < 0.25) >= 0.9 * len(group) and \
            len({norm(t) for _, t in group}) >= 0.9 * len(group)
        if pieces or (len(group) <= max(12, book.total // 3) and len(group) <= 12 * len(levels[0])):
            levels.append(group)
            break
    if not levels:
        levels = [taken]
    entries = [_Entry(t, l.page, l, level=n + 1) for n, group in enumerate(levels) for l, t in group]
    entries.sort(key=lambda e: e.line.at)
    _place_parts(entries)
    return [(e.level, e.title, e.page + 1) for e in entries]


def _from_openings(book: Book, skip: set[int]) -> list[Entry]:
    """Titles in the text's own type: a short line, sunk the same way, where a new page starts after a
    short one."""
    sure: Counter = Counter()
    alike: dict[tuple, list[Line]] = defaultdict(list)
    previous_end = 0.0
    for p, page in enumerate(book.pages):
        lines = [l for l in page if not book.running(l) and not _JUST_NUMBER.match(l.text)]
        if not lines:
            continue
        l = min(lines, key=lambda o: o.y)
        if p not in skip and 0.12 <= l.y <= 0.5 and len(l.text) <= 60 \
                and not l.text.rstrip().endswith((".", ",", ";", ":", "?", "!", "”", "\"")) and 0.4 < _centre(l) < 0.6 \
                and book.isolated(l):
            key = round(l.size), l.bold, l.text.isupper(), round(l.y * 25)
            alike[key].append(l)
            if previous_end < 0.75:
                sure[key] += 1
        previous_end = max(o.bottom for o in lines)
    if not sure or sure.most_common(1)[0][1] < 4:
        return []
    found = alike[sure.most_common(1)[0][0]]
    if not _covers(book, [l.page for l in found]) or len({norm(l.text) for l in found}) < 0.9 * len(found):
        return []
    return [(1, l.text, l.page + 1) for l in found]


# ------------------------------------------------------------------ putting it together

def _fill(book: Book, entries: list[Entry], marks: list[_Mark]) -> list[Entry]:
    """Adds the counted chapters under any entry that has a run of them and nothing below it."""
    if not marks or not entries:
        return entries
    out: list[tuple] = []
    known = {(page, _key(t)) for _, t, page in entries}
    listed = {page for _, _, page in entries}
    where = [book.position(page - 1, t) for _, t, page in entries]
    spots = [m.line.at for m in marks]
    own = {(m.line.page + 1, _key(m.title)): m for m in marks}
    # (Where a listed title can't be found on its page, its marks can't be told from the one before's.)
    vague = {page for (_, _, page), w in zip(entries, where) if w[1] == 0.0}
    for i, (lvl, title, page) in enumerate(entries):
        out.append((lvl, title, page, -1))
        # It has its own parts already (an Epilogue listed under it doesn't count).
        j = i + 1
        while j < len(entries) and entries[j][0] > lvl:
            if not (_DIVISION.match(entries[j][1]) or _is_matter(entries[j][1])):
                break
            j += 1
        if j < len(entries) and entries[j][0] > lvl:
            continue
        itself = own.get((page, _key(title)))       # the entry is one of the counted chapters
        # To the next entry at this level or above: by place on the page, as short books share pages.
        end = next((where[j] for j in range(i + 1, len(entries)) if entries[j][0] <= lvl), (book.total, 0.0))
        first = itself.line.at if itself else (where[i][0], where[i][1] - 0.01)
        inside = marks[bisect_left(spots, first):bisect_left(spots, end)]
        # Not the ones the list already names; chapter 1 may share its entry's page.
        fresh = [m for m in inside if (m.line.page + 1, _key(m.title)) not in known
                 and not (m.line.page + 1 in listed and m.line.page + 1 != page and m.line.page + 1 in vague)
                 and _key(m.title) != _key(title)]
        if itself:          # the chapters the list skipped come after it, not under it
            out.extend((lvl, m.title, m.line.page + 1, -1) for m in fresh if m.n > itself.n)
        # Only a run that belongs here: it counts from the start, or is long enough to mean something.
        elif len(fresh) >= 2 and (inside[0].n <= 2 or len(fresh) >= 3):
            below = lvl if _DIVISION.match(title) or (_is_matter(title) and not _CLOSING.match(title)) \
                else min(3, lvl + 1)
            out.extend((below, m.title, m.line.page + 1, i) for m in fresh)
    seen: set = set()
    return [e[:3] for e in out if not (e in seen or seen.add(e))]


def _fill_marks(book: Book, plan: Plan) -> list[_Mark]:
    """The counts sure enough to be hung under listed entries: a numbered or roman one only if it is
    set as a heading, since in the text's own size it is as likely a list."""
    s = plan.chapters
    if s is None or (s.kind in ("numbered", "roman", "plain") and s.size < book.body + 0.9):
        return []
    return s.marks


def _over_restarts(book: Book, plan: Plan, heads: list[tuple[Line, str]]) -> list[tuple[Line, str]]:
    """The count starts again: the larger headings it counts within (books of a Bible, say)."""
    marks = plan.chapters.marks
    starts = [i for i, m in enumerate(marks) if i == 0 or m.n <= marks[i - 1].n]
    if len(starts) < 2:
        return []
    heads = sorted(heads, key=lambda h: h[0].at)
    spots = [l.at for l, _ in heads]
    least = book.body + 0.9 if plan.chapters.kind in ("bare", "verse", "plain") else None
    segments: list[list[tuple[Line, str]]] = []
    for i in starts:
        m = marks[i]
        previous = marks[i - 1].line.at if i else (-1, 0.0)
        between = heads[bisect_right(spots, previous):bisect_left(spots, m.line.at)]
        segments.append([(l, t) for l, t in between
                         if l.size > (least if least is not None else m.line.size + 0.4) and not _DIVISION.match(t)])
    # The one style of heading found before most restarts (the larger, if two are as common).
    seen: Counter = Counter(size for seg in segments for size in {round(l.size) for l, _ in seg})
    if not seen:
        return []
    style = max(seen, key=lambda size: (seen[size], size))
    out = [next((h for h in reversed(seg) if round(h[0].size) == style), None) for seg in segments]
    return [h for h in out if h]


def _names_a_chapter(marks: list[_Mark], l: Line, title: str) -> bool:
    """Whether this heading is the name of a numbered chapter, set under its number or on the next page."""
    k = norm(title)

    def same(m: _Mark) -> bool:
        name = _unnumbered(m.title)
        return k in norm(m.title) or (len(name) >= 14 and k.startswith(name))

    return bool(k) and any(same(m) for m in marks if m.line.page in (l.page, l.page - 1))


def _divisions(book: Book, marks: list[_Mark], heads: list[tuple[Line, str]], taken: set) -> list[tuple[Line, str]]:
    """Prologue, interlude, epilogue and the like, and unnumbered chapters set just like the numbered
    ones, wherever they stand."""
    styles = {(round(m.line.size), m.line.bold) for m in marks}
    names = {m.name_style for m in marks if m.name_style}
    out: list[tuple[Line, str]] = []
    for page in book.pages:
        top = next((l for l in page if not book.running(l) and not _JUST_NUMBER.match(l.text)), None)
        for l in page:
            if _DIVISION.match(l.text) and l.at not in taken and not book.running(l) \
                    and (book.heading_like(l) or ((round(l.size), l.bold) in styles and book.isolated(l))
                         or (l is top and book.isolated(l) and (l.text.isupper() or 0.42 < _centre(l) < 0.58))):
                out.append((l, l.text))
    large = max(book.body * 1.18, book.body + 1.5)
    alike: list[tuple[Line, str]] = []
    for l, t in heads:
        style = round(l.size), l.bold
        if l.at not in taken and l.y < 0.3 and l.size >= large and (style in names or (style in styles and not names)) \
                and not _DIVISION.match(t) and not _MATTER.match(t) and not _names_a_chapter(marks, l, t):
            alike.append((l, t))
    # A few are unnumbered chapters ("Author's Note"); many are subheads that happen to be set alike.
    return out + alike if len(alike) <= max(3, len(marks) // 4) else out


def _from_numbering(book: Book, plan: Plan, heads: list[tuple[Line, str]]) -> list[Entry]:
    if plan.chapters is None or len(plan.chapters.marks) < 3:
        return []
    marks = plan.chapters.marks
    entries: list[tuple[int, str, int, float]] = []        # level, title, page, position on it
    ranks = {s.kind for s in plan.above}
    for s in plan.above:
        level = 2 if s.kind == "part" and len(ranks) > 1 else 1
        entries += [(level, m.title, m.line.page + 1, m.line.at[1]) for m in s.marks]
    if not plan.above:
        entries += [(1, t, l.page + 1, l.at[1]) for l, t in _over_restarts(book, plan, heads)]
    level = min(3, 1 + max((e[0] for e in entries), default=0))
    entries += [(level, m.title, m.line.page + 1, m.line.at[1]) for m in marks]
    taken = {(p - 1, y) for _, _, p, y in entries}
    # Front and back matter isn't numbered, but it is part of the book.
    first, last = marks[0].line.page, marks[-1].line.page
    for l, t in heads:
        if _MATTER.match(t) and not _DIVISION.match(t) and l.at not in taken and (l.page < first or l.page > last) \
                and not _names_a_chapter(marks, l, t):
            entries.append((1, t, l.page + 1, l.at[1]))
            taken.add(l.at)
    front = [l.size for l, t in heads if _MATTER.match(t) and l.page < first and l.at in taken]
    for l, t in heads:
        if front and l.page < first and l.at not in taken and l.size >= min(front) - 0.3 \
                and not _names_a_chapter(marks, l, t) and not _DIVISION.match(t) \
                and sum(1 for o in book.pages[l.page] if abs(o.size - book.body) < 0.6 and len(o.text) > 40
                        and o.at > l.at) >= 3:
            entries.append((1, t, l.page + 1, l.at[1]))
            taken.add(l.at)
    # A prologue before everything and an epilogue after it stand outside the parts.
    begin = min([marks[0].line.at] + [s.marks[0].line.at for s in plan.above])
    for l, t in _divisions(book, marks, heads, taken):
        if l.at not in taken and not _names_a_chapter(marks, l, t):
            outside = _DIVISION.match(t) and (l.at < begin or l.at > marks[-1].line.at)
            entries.append((1 if outside else level, t, l.page + 1, l.at[1]))
            taken.add(l.at)
    entries.sort(key=lambda e: (e[2], e[3], e[0]))
    return _with_sections(entries, heads, taken, level, {(round(m.line.size), m.line.bold) for m in marks})


def _with_sections(placed: list[tuple], heads: list[tuple[Line, str]], taken: set, level: int,
                   chapter_style: set = frozenset()) -> list[Entry]:
    """Adds the headings inside counted chapters, when one size of type is clearly used for that."""
    entries = [(lvl, t, p) for lvl, t, p, _ in placed]
    chapters = [(t, p) for lvl, t, p in entries if lvl == level]
    if len(chapters) < 3 or level >= 3:
        return entries
    starts = [p for _, p in chapters]
    listed = {(p, _key(t)) for _, t, p in entries}
    named: dict[int, list[str]] = defaultdict(list)
    for t, p in chapters:
        named[p].append(norm(t))
    by_size: dict[int, list[tuple[Line, str]]] = defaultdict(list)
    for l, t in heads:
        page = l.page + 1
        if (round(l.size), l.bold) in chapter_style:
            continue                        # set like the chapters: a translation's, not a section
        if page < starts[0] or l.at in taken or (page, _key(t)) in listed or _MATTER.match(t) \
                or _word(t) in ("chapter", "chap"):
            continue
        k = norm(t)
        if k and any(k in c for p in (page, page - 1) for c in named.get(p, ())):
            continue                        # the chapter's own name, on its page or the next
        by_size[round(l.size)].append((l, t))
    for size in sorted(by_size, reverse=True):
        group = by_size[size]
        holding = {bisect_right(starts, l.page + 1) for l, _ in group}
        if len(holding) >= 0.5 * len(starts) and len(group) <= 12 * len(starts):
            merged = placed + [(level + 1, t, l.page + 1, l.at[1]) for l, t in group]
            merged.sort(key=lambda e: (e[2], e[3], e[0]))       # as they stand on the page
            return [(lvl, t, p) for lvl, t, p, _ in merged]
    return entries


def _trim(entries: list[Entry], marks: list[_Mark]) -> list[Entry]:
    """Too long a list loses its finest levels before it loses any chapter."""
    chapters = {(m.title, m.line.page + 1) for m in marks}
    for depth in (3, 2):
        if len(entries) > _MAX_ENTRIES:
            entries = [e for e in entries if e[0] != depth or (e[1], e[2]) in chapters]
    return entries[:_MAX_ENTRIES]


def fill_bookmarks(book: Book, entries: list[Entry]) -> list[Entry]:
    """Bookmarks that stop at parts or books: add the chapters counted under them. Only headings that
    are unmistakably chapters, and only when the bookmarks name none themselves."""
    if not entries or len(entries) > _MAX_ENTRIES \
            or any(_word(t) in ("chapter", "chap", "psalm") for _, t, _ in entries):
        return entries
    marks = _choose(book, [s for s in sequences(book) if s.kind in ("chapter", "verse", "psalm")], []).chapters
    if marks is None:
        return entries
    filled = _fill(book, entries, marks.marks)
    return filled if len(filled) <= _MAX_ENTRIES else entries


def _midway(book: Book, entries: list[Entry], marks: list[_Mark]) -> set[tuple[str, int]]:
    """The entries with running text above them on their page: what comes before ends there too."""
    spots = {(m.title, m.line.page + 1): m.line.at for m in marks}
    out: set[tuple[str, int]] = set()
    for _, title, page in entries:
        y = (spots[title, page] if (title, page) in spots else book.position(page - 1, title))[1]
        if y >= 1:                      # in the right column: the left one comes first
            out.add((title, page))
            continue
        if y <= 0.05:
            continue
        lines = [l for l in book.pages[page - 1] if l.y < y - 0.01 and not book.running(l)
                 and not _JUST_NUMBER.match(l.text)]
        # Text in the body's type that runs on from the top (an epigraph is smaller, or sunk), or a
        # good few lines of anything starting there.
        body = [l.y for l in lines if abs(l.size - book.body) < 0.6 and len(l.text) > 20]
        if (body and (min(body) < 0.17 or len(body) >= 4)) \
                or (len(lines) >= 3 and min(l.y for l in lines) < 0.17 and y - min(l.y for l in lines) > 4 * book.step
                    and all(l.size <= book.body + 0.5 and not l.bold for l in lines)):     # not its own heading
            out.add((title, page))
    return out


def find(book: Book, links: Callable[[int], list]) -> list[Entry]:
    """`links(page)` gives the links on a 0-based page as (x0, y0, x1, y1, target page), the box in
    fractions of the page."""
    if book.total < 2 or not book.body:
        return []
    runs = _contents_pages(book, links)
    # (A chapter may open with a linked list of its own sections: its title is still a heading.)
    contents = {p for run in runs for p in run if _is_contents_page(book, p)
                or not any(l.size >= 1.5 * book.body and re.search(r"[^\W\d_]{3}", l.text) for l in book.pages[p][:4])}
    heads = _large_headings(book, contents)
    plan = _choose(book, sequences(book, heads), heads)
    def skeleton(found: list[Entry]) -> bool:
        return all(_is_matter(t) or _DIVISION.match(t) or _word(t) in _ABOVE_CHAPTERS for _, t, _ in found)

    entries = _from_contents(book, runs, links)
    if entries:
        listed, entries = entries, _fill(book, sorted(entries, key=lambda e: e[2]), _fill_marks(book, plan))
        # A list of the front and back matter only, with no chapters to be had from the pages either.
        if plan.chapters and skeleton(listed) and skeleton(entries):
            entries = []
    if not entries:
        entries = _from_numbering(book, plan, heads)
        typed = _from_type(book, heads)
        # Numbering that leaves most of a book undivided is a list inside one chapter, not the chapters.
        if not entries or (not _covers(book, [p - 1 for _, _, p in entries]) and len(typed) >= 3):
            entries = _fill(book, typed, plan.items.marks if plan.items else _fill_marks(book, plan)) if typed else entries
        if len(entries) < 3:
            entries = _from_openings(book, contents) or entries
    if len(entries) < 2:
        return []
    marks = plan.chapters.marks if plan.chapters else []
    entries = _trim(entries, marks)
    book.midway = _midway(book, entries, marks)
    return entries
