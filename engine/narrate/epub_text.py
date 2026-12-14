"""Read an EPUB for narration, page by page, the way `pdf_text` reads a PDF.

An EPUB has no pages, but everything in the app that picks what to narrate does: page ranges,
chapters, the Choose Pages window, Save as PDF, the library's "pp. 12–14". So the book is laid out
once, by MuPDF, as a 6×9" paperback, and that layout is kept as a PDF (the *rendition*) that the app
shows and copies pages from exactly as it would a PDF's.

The text, though, comes from the book's own XHTML, not from the laid-out pages: an EPUB says outright
what a PDF only hints at with font sizes and positions — which elements are headings, footnotes,
endnotes, note marks, captions and print page numbers. Each paragraph is then found in the
rendition's text and filed under the page it starts on, so a page range narrates whole paragraphs.

The result is the same `pdf_text.Document` (clean and literal readings per page, an outline), so the
rest of the engine and the app don't need to know which kind of file it was.
"""
from __future__ import annotations

import bisect
import hashlib
import os
import posixpath
import re
import time
import unicodedata
import zipfile
from dataclasses import dataclass, field
from html.parser import HTMLParser
from typing import Callable
from urllib.parse import unquote
import xml.etree.ElementTree as ET

import pymupdf as fitz

from . import pdf_text

# A 6×9" trade paperback at 11 pt: pages about as full as a printed book's.
LAYOUT = {"width": 432, "height": 648, "fontsize": 11}
# Bump when the layout or the way the rendition is made changes, so cached renditions are rebuilt.
RENDITION_VERSION = 1


class EpubError(Exception):
    """A book that can't be read, with a message fit to show the user."""


def is_epub(path: str) -> bool:
    """An .epub file, or an unpacked one (Apple Books keeps EPUBs as folders)."""
    if os.path.isdir(path):
        return os.path.isfile(os.path.join(path, "META-INF", "container.xml"))
    if path.lower().endswith(".epub"):
        return True
    try:
        with open(path, "rb") as f:
            head = f.read(64)
        return head.startswith(b"PK") and b"mimetypeapplication/epub+zip" in head
    except OSError:
        return False


# ------------------------------------------------------------------ the package

class _Package:
    """The files of an EPUB, zipped or unpacked, by their path inside the book."""

    def __init__(self, path: str):
        self.path = path
        self.dir = path if os.path.isdir(path) else None
        self.zip = None
        if self.dir is None:
            try:
                self.zip = zipfile.ZipFile(path)
            except (zipfile.BadZipFile, OSError) as e:
                raise EpubError("That EPUB is damaged — it isn't a readable ZIP archive.") from e
            self.names = {n: n for n in self.zip.namelist()}
        else:
            self.names = {}
            for root, _, files in os.walk(path):
                for f in files:
                    rel = os.path.relpath(os.path.join(root, f), path).replace(os.sep, "/")
                    self.names[rel] = rel
        # Hrefs aren't always cased like the files they point at.
        self.folded = {n.casefold(): n for n in self.names}

    def find(self, name: str) -> str | None:
        name = name.lstrip("/")
        return self.names.get(name) or self.folded.get(name.casefold())

    def read(self, name: str) -> bytes:
        real = self.find(name)
        if real is None:
            raise KeyError(name)
        if self.zip is not None:
            return self.zip.read(real)
        with open(os.path.join(self.dir, real), "rb") as f:
            return f.read()

    def close(self) -> None:
        if self.zip is not None:
            self.zip.close()


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1].rsplit(":", 1)[-1].lower()


def _xml(data: bytes):
    try:
        return ET.fromstring(data)
    except ET.ParseError:
        # Undeclared entities (&nbsp; in an OPF) are the usual culprit.
        return ET.fromstring(re.sub(rb"&(?!(amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)", b"&amp;", data))


@dataclass
class _Book:
    title: str
    author: str
    spine: list[str]                    # content documents in reading order (paths inside the book)
    media: dict[str, str]               # path → media type
    fixed_layout: bool = False


def _read_package(pkg: _Package) -> _Book:
    try:
        container = _xml(pkg.read("META-INF/container.xml"))
    except KeyError as e:
        raise EpubError("That EPUB is damaged — it has no META-INF/container.xml.") from e
    except ET.ParseError as e:
        raise EpubError("That EPUB is damaged — its container.xml can't be read.") from e
    opf_path = next((el.get("full-path") for el in container.iter() if _local(el.tag) == "rootfile"
                     and el.get("full-path")), None)
    if not opf_path or pkg.find(opf_path) is None:
        raise EpubError("That EPUB is damaged — its package file is missing.")
    try:
        opf = _xml(pkg.read(opf_path))
    except ET.ParseError as e:
        raise EpubError("That EPUB is damaged — its package file can't be read.") from e
    base = posixpath.dirname(opf_path)

    manifest: dict[str, tuple[str, str]] = {}
    title = author = ""
    fixed = False
    spine_ids: list[str] = []
    for el in opf.iter():
        tag = _local(el.tag)
        if tag == "item" and el.get("id") and el.get("href"):
            href = posixpath.normpath(posixpath.join(base, unquote(el.get("href").split("#")[0])))
            manifest[el.get("id")] = (href, (el.get("media-type") or "").lower())
        elif tag == "itemref" and el.get("idref"):
            spine_ids.append(el.get("idref"))
        elif tag == "title" and not title and (el.text or "").strip():
            title = el.text.strip()
        elif tag == "creator" and not author and (el.text or "").strip():
            author = el.text.strip()
        elif tag == "meta" and el.get("property") == "rendition:layout" and (el.text or "").strip() == "pre-paginated":
            fixed = True
    spine = [manifest[i][0] for i in spine_ids if i in manifest]
    media = {href: mt for href, mt in manifest.values()}
    if not spine:
        raise EpubError("That EPUB is damaged — it doesn't list any chapters.")
    return _Book(title=title, author=author, spine=spine, media=media, fixed_layout=fixed)


_FONT_OBFUSCATION = {"http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"}
_FONT_EXT = (".otf", ".ttf", ".woff", ".woff2", ".pfb", ".pfm", ".eot")
_DRM = ("This EPUB is copy-protected (DRM), so its text can't be read. Fenrir can read DRM-free EPUBs — "
        "many publishers, Project Gutenberg and Standard Ebooks sell or share them.")


def _check_drm(pkg: _Package, book: _Book) -> None:
    """Refuse a copy-protected book with a clear reason, rather than narrating scrambled bytes.
    Obfuscated fonts (common, and harmless) are not DRM."""
    if pkg.find("META-INF/sinf.xml"):
        raise EpubError("This EPUB was bought from Apple Books and is copy-protected (DRM), so only the "
                        "Books app can open it. Fenrir can read DRM-free EPUBs.")
    if pkg.find("META-INF/rights.xml") or pkg.find("META-INF/license.lcpl") or pkg.find("license.lcpl"):
        raise EpubError(_DRM)
    if pkg.find("META-INF/encryption.xml"):
        try:
            enc = _xml(pkg.read("META-INF/encryption.xml"))
        except (KeyError, ET.ParseError):
            enc = None
        spine = {s.casefold() for s in book.spine}
        for data in (e for e in (enc.iter() if enc is not None else []) if _local(e.tag) == "encrypteddata"):
            algo = next((m.get("Algorithm", "") for m in data.iter() if _local(m.tag) == "encryptionmethod"), "")
            uri = next((unquote(r.get("URI", "")) for r in data.iter() if _local(r.tag) == "cipherreference"), "")
            uri = posixpath.normpath(uri.lstrip("/"))
            if uri.casefold() in spine or (algo not in _FONT_OBFUSCATION and not uri.lower().endswith(_FONT_EXT)):
                raise EpubError(_DRM)
    # Belt and braces: an encrypted chapter is noise, not markup.
    for name in book.spine[:3]:
        try:
            head = pkg.read(name)[:2048]
        except KeyError:
            continue
        if head and b"<" not in head:
            raise EpubError(_DRM)


# ------------------------------------------------------------------ XHTML → a small tree

_VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
         "track", "wbr", "image"}
# A new one of these ends a <p> left open (HTML-ish content documents do that).
_CLOSES_P = {"p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "dl", "table", "blockquote", "pre",
             "section", "article", "aside", "header", "footer", "figure", "hr", "address", "li", "dt", "dd"}


class _Node:
    __slots__ = ("tag", "attrs", "children", "_ctx")

    def __init__(self, tag: str, attrs: dict[str, str]):
        self.tag, self.attrs, self.children = tag, attrs, []
        self._ctx: list[str] | None = None        # what the walker set up on entering it


class _TreeBuilder(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.root = _Node("#root", {})
        self.stack = [self.root]

    def _node(self, tag, attrs):
        tag = tag.rsplit(":", 1)[-1]
        return tag, _Node(tag, {k.lower(): (v or "") for k, v in attrs})

    def handle_starttag(self, tag, attrs):
        tag, node = self._node(tag, attrs)
        if tag in _CLOSES_P:
            while len(self.stack) > 1 and self.stack[-1].tag == "p":
                self.stack.pop()
        if tag in ("li", "dt", "dd"):
            # An open item of the same list ends here.
            for i in range(len(self.stack) - 1, 0, -1):
                t = self.stack[i].tag
                if t in ("ul", "ol", "dl", "table"):
                    break
                if t in ("li", "dt", "dd"):
                    del self.stack[i:]
                    break
        self.stack[-1].children.append(node)
        if tag not in _VOID:
            self.stack.append(node)

    def handle_startendtag(self, tag, attrs):
        _, node = self._node(tag, attrs)
        self.stack[-1].children.append(node)

    def handle_endtag(self, tag):
        tag = tag.rsplit(":", 1)[-1]
        for i in range(len(self.stack) - 1, 0, -1):
            if self.stack[i].tag == tag:
                del self.stack[i:]
                return

    def handle_data(self, data):
        self.stack[-1].children.append(data)


def _decode(data: bytes) -> str:
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16", errors="replace")
    if data.startswith(b"\xef\xbb\xbf"):
        return data[3:].decode("utf-8", errors="replace")
    m = re.match(rb"\s*<\?xml[^>]*encoding=[\"']([\w.:-]+)", data)
    enc = m.group(1).decode("ascii") if m else "utf-8"
    try:
        return data.decode(enc)
    except (LookupError, UnicodeDecodeError):
        try:
            return data.decode("utf-8")
        except UnicodeDecodeError:
            return data.decode("cp1252", errors="replace")


def _parse(data: bytes) -> _Node:
    b = _TreeBuilder()
    b.feed(_decode(data))
    b.close()
    return b.root


# ------------------------------------------------------------------ the tree → paragraphs

_BLOCK = {"p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "dt", "dd", "blockquote", "pre", "figcaption",
          "caption", "tr", "table", "thead", "tbody", "tfoot", "section", "article", "aside", "header", "footer",
          "nav", "figure", "ul", "ol", "dl", "body", "html", "hr", "address", "center", "main", "hgroup",
          "details", "summary", "fieldset", "legend", "form", "#root"}
_SKIP = {"head", "script", "style", "title", "math", "svg", "rt", "rp", "noscript", "template", "iframe", "object",
         "video", "audio", "canvas", "select", "button", "textarea", "input", "map"}
_NOTE_TYPES = {"footnote", "endnote", "rearnote", "note", "footnotes", "endnotes", "rearnotes"}
_NOTE_ROLES = {"doc-footnote", "doc-endnote", "doc-endnotes"}
_NOTE_CLASS = re.compile(r"^(foot|end)notes?\b|^(fn|fnote|ftnote)s?\d*$|^(foot|end)note[-_]", re.I)
_PAGEBREAK_CLASS = re.compile(r"^page-?(break|num|number|no)s?$|^pagebreak", re.I)
_CAPTION_CLASS = re.compile(r"^(fig|figure|image|img|table|photo)?-?caption", re.I)
_SHORT_MARK = re.compile(r"[\[(]?\s*(\d{1,4}|[*†‡§¶#]{1,3}|[a-z]{1,2}|[ivxlc]{1,5})\s*[\])]?\.?", re.I)
_NUMERIC_MARK = re.compile(r"[\[(]?\s*(\d{1,4}|[*†‡§¶#]{1,3})\s*[\])]?\.?")
_HIDDEN_STYLE = re.compile(r"display\s*:\s*none|visibility\s*:\s*hidden", re.I)


@dataclass
class _Unit:
    doc: int                         # spine index
    kind: str                        # body | heading | note | caption | pagenum
    level: int = 0                   # 1–6 for headings
    text: str = ""                   # everything, as written (whitespace not yet tidied)
    marks: list[tuple[int, int]] = field(default_factory=list)   # note marks / page labels inside `text`
    ids: set[str] = field(default_factory=set)                   # "file#id" of elements inside it
    containers: tuple[str, ...] = ()                              # "file#id" of block elements around it
    lead: str | None = None          # target of a short link it opens with (a note's "1." back to its mark)
    links: list[str] = field(default_factory=list)                # every fragment link in it
    explicit_note: bool = False


def _tokens(v: str) -> set[str]:
    return {t for t in re.split(r"\s+", v.lower()) if t}


def _text_of(node: _Node) -> str:
    out, stack = [], [node]
    while stack:
        n = stack.pop()
        if isinstance(n, str):
            out.append(n)
        elif n.tag not in _SKIP:
            stack.extend(reversed(n.children))
    return "".join(out)


class _Walker:
    """Turns one content document into units, in document order."""

    def __init__(self, doc: int, name: str, root: _Node, refs: list, sources: set, hidden: set[str]):
        self.doc, self.name, self.root = doc, name, root
        self.hidden = hidden              # classes the stylesheets hide
        self.units: list[_Unit] = []
        self.refs = refs                  # (target, mark text) of every note mark found
        self.sources = sources            # "file#id" of the note marks themselves
        self.cur: _Unit | None = None
        self.kinds: list[tuple[str, int]] = []     # (kind, level) of the elements we're inside
        self.containers: list[str] = []
        self.marking = 0                  # inside a note mark or page label
        self.cell = 0                     # cells seen in the current table row

    def resolve(self, href: str) -> str | None:
        if "#" not in href or re.match(r"^[a-z][a-z0-9+.-]*:", href, re.I):
            return None
        path, frag = href.split("#", 1)
        path = posixpath.normpath(posixpath.join(posixpath.dirname(self.name), unquote(path))) if path else self.name
        return f"{path}#{unquote(frag)}"

    def kind(self) -> tuple[str, int]:
        if self.kinds:
            # Notes win over everything else; then the innermost.
            for k in self.kinds:
                if k[0] == "note":
                    return k
            return self.kinds[-1]
        return ("body", 0)

    def unit(self) -> _Unit:
        if self.cur is None:
            kind, level = self.kind()
            self.cur = _Unit(doc=self.doc, kind=kind, level=level, containers=tuple(self.containers),
                             explicit_note=kind == "note")
        return self.cur

    def flush(self) -> None:
        u, self.cur = self.cur, None
        self.cell = 0
        if u is None or not u.text.strip():
            return
        if u.marks and u.kind == "body":
            spoken = "".join(u.text[a:b] for a, b in self._unmarked(u))
            if not re.search(r"\w", spoken):
                # Only page labels or a lone mark: a print page number on a line of its own.
                u.kind = "pagenum"
        self.units.append(u)

    @staticmethod
    def _unmarked(u: _Unit):
        pos = 0
        for a, b in u.marks:
            yield pos, a
            pos = b
        yield pos, len(u.text)

    def add_text(self, s: str) -> None:
        if not s:
            return
        if self.cur is None and not s.strip():
            return
        u = self.unit()
        start = len(u.text)
        u.text += s
        if self.marking:
            if u.marks and u.marks[-1][1] == start:
                u.marks[-1] = (u.marks[-1][0], len(u.text))
            else:
                u.marks.append((start, len(u.text)))

    def at_start(self) -> bool:
        return self.cur is None or not re.search(r"\w", self.cur.text)

    def walk(self) -> list[_Unit]:
        # Iterative, so a deeply nested (or badly unclosed) document can't overflow the stack.
        stack: list = [("enter", self.root)]
        while stack:
            op, n = stack.pop()
            if op == "text":
                self.add_text(n)
            elif op == "exit":
                self.leave(n)
            else:
                if isinstance(n, str):
                    self.add_text(n)
                    continue
                if not self.enter(n):
                    continue
                stack.append(("exit", n))
                stack.extend(("enter", c) for c in reversed(n.children))
        self.flush()
        return self.units

    def enter(self, n: _Node) -> bool:
        a = n.attrs
        if n.tag in _SKIP or "hidden" in a or _HIDDEN_STYLE.search(a.get("style", "")):
            return False
        if self.hidden and a.get("class") and _tokens(a["class"]) & self.hidden:
            return False
        types = _tokens(a.get("epub:type", ""))
        role = a.get("role", "").lower()
        classes = _tokens(a.get("class", ""))
        ident = f"{self.name}#{a['id']}" if a.get("id") else None
        block = n.tag in _BLOCK

        note = bool(types & _NOTE_TYPES) or role in _NOTE_ROLES or any(_NOTE_CLASS.match(c) for c in classes)
        pagebreak = "pagebreak" in types or role == "doc-pagebreak" or any(_PAGEBREAK_CLASS.match(c) for c in classes)

        if n.tag == "br":
            u = self.cur
            if u is not None and u.text.endswith(" "):
                u.text = u.text[:-1]
                self.flush()                       # <br><br>: a paragraph break in all but name
            elif u is not None:
                u.text += " "                 # a line break: a space, unless another follows
            return False
        if n.tag in ("img", "image"):
            return False

        pushed: list[str] = []
        if block:
            self.flush()
            if ident:
                self.containers.append(ident)
                pushed.append("container")
            kind = None
            if note:
                kind = ("note", 0)
            elif n.tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
                kind = ("heading", int(n.tag[1]))
            elif n.tag in ("figcaption", "caption") or any(_CAPTION_CLASS.match(c) for c in classes):
                kind = ("caption", 0)
            elif pagebreak:
                kind = ("pagenum", 0)
            if kind:
                self.kinds.append(kind)
                pushed.append("kind")
        else:
            if n.tag in ("td", "th"):
                if self.cell and self.cur is not None and re.search(r"\w\s*$", self.cur.text):
                    self.add_text(",")
                self.add_text(" ")
                self.cell += 1
            if note and not self.marking:
                # An inline note (a <span epub:type="footnote">) runs as its own paragraph.
                self.flush()
                self.kinds.append(("note", 0))
                pushed.append("kind")
                pushed.append("flush")
            if ident:
                self.unit().ids.add(ident)
            if pagebreak:
                self.marking += 1
                pushed.append("mark")
            elif n.tag == "a" and a.get("href"):
                self.link(n, types, role, ident, pushed)
            elif n.tag == "sup" and not self.marking:
                link = next((c for c in n.children if isinstance(c, _Node) and c.tag == "a" and c.attrs.get("href")), None)
                text = _text_of(n).strip()
                if link is not None and _SHORT_MARK.fullmatch(text) and not self.at_start():
                    # <sup><a href="#n1">1</a></sup>: the whole superscript is the mark.
                    self.marking += 1
                    pushed.append("mark")
                    if ident:
                        self.sources.add(ident)
        n._ctx = pushed
        return True

    def link(self, n: _Node, types: set[str], role: str, ident: str | None, pushed: list[str]) -> None:
        target = self.resolve(n.attrs["href"])
        if target is None:
            return
        u = self.unit()
        u.links.append(target)
        text = _text_of(n).strip()
        short = bool(_SHORT_MARK.fullmatch(text))
        backlink = "backlink" in types or role == "doc-backlink"
        if backlink or (short and self.at_start()):
            if u.lead is None and self.at_start():
                u.lead = target
            return
        explicit = "noteref" in types or role == "doc-noteref"
        in_sup = self.marking > 0 or any(isinstance(c, _Node) and c.tag == "sup" for c in n.children)
        if (explicit and len(text) <= 8) or (short and (in_sup or _NUMERIC_MARK.fullmatch(text))):
            self.refs.append((target, text))
            if ident:
                self.sources.add(ident)
            if not self.marking:
                self.marking += 1
                pushed.append("mark")

    def leave(self, n: _Node) -> None:
        pushed = n._ctx or []
        if n.tag in _BLOCK:
            self.flush()
        for p in reversed(pushed):
            if p == "mark":
                self.marking -= 1
            elif p == "kind":
                if "flush" in pushed:
                    self.flush()
                self.kinds.pop()
            elif p == "container":
                self.containers.pop()



_CSS_RULE = re.compile(r"([^{}]+)\{([^{}]*)\}")
_CSS_SIMPLE_CLASS = re.compile(r"^[a-z0-9]*\.([\w-]+)$", re.I)


def _hidden_classes(css: str) -> set[str]:
    """Classes the book's stylesheets hide outright (`.x { display: none }`): text that never shows."""
    css = re.sub(r"/\*.*?\*/", "", css, flags=re.S)
    out: set[str] = set()
    for selectors, body in _CSS_RULE.findall(css):
        if _HIDDEN_STYLE.search(body):
            for sel in selectors.split(","):
                m = _CSS_SIMPLE_CLASS.match(sel.strip())
                if m:
                    out.add(m.group(1).lower())
    return out


def _inline_css(root: _Node) -> str:
    out, stack = [], [root]
    while stack:
        n = stack.pop()
        if isinstance(n, _Node):
            if n.tag == "style":
                out += [c for c in n.children if isinstance(c, str)]
            else:
                stack.extend(n.children)
    return "\n".join(out)


def _norm(s: str) -> str:
    """Letters and digits only, case-folded: how a paragraph is recognized in the laid-out pages,
    whatever the CSS did to its case, spacing, ligatures or list numbering."""
    return re.sub(r"[\W_]+", "", unicodedata.normalize("NFKC", s).casefold())


def _resolve_notes(units: list[_Unit], refs: list[tuple[str, str]], sources: set[str]) -> None:
    """Endnotes and footnotes that aren't marked as such: the paragraphs note marks point to. A target
    only counts if it looks like a note — it starts with the mark's number, or links back — so an
    index entry pointing into the text can't turn a chapter into a "note"."""
    marks: dict[str, str] = {}
    for target, text in refs:
        marks.setdefault(target, _norm(text))
    back_files = {s.split("#", 1)[0] for s in sources}

    def links_back(u: _Unit) -> bool:
        return any(l in sources or l.split("#", 1)[0] in back_files for l in u.links)

    def starts_with_mark(u: _Unit, mark: str) -> bool:
        return bool(mark) and _norm(u.text[:40]).startswith(mark)

    def words(us) -> int:
        return sum(len(u.text.split()) for u in us)

    for u in units:
        if u.kind == "heading" and not u.explicit_note:
            continue
        if u.lead and u.lead in sources:
            u.kind = "note"
            continue
        for ident in u.ids:
            if ident in marks and (starts_with_mark(u, marks[ident]) or links_back(u)) and words([u]) <= 600:
                u.kind = "note"
                break
    # A note that is a whole element (<aside id="n1"> or <li id="n1"> holding a paragraph or two).
    groups: dict[str, list[_Unit]] = {}
    for u in units:
        for c in u.containers:
            if c in marks:
                groups.setdefault(c, []).append(u)
    for ident, us in groups.items():
        # Notes are short and have no headings: a chapter a contents link points to is neither.
        if len(us) > 12 or words(us) > 800 or any(u.kind == "heading" for u in us):
            continue
        if starts_with_mark(us[0], marks[ident]) or any(links_back(u) for u in us) or us[0].lead in sources:
            for u in us:
                if u.kind != "heading":
                    u.kind = "note"


_SENTENCE_GAP = re.compile(r"\s+")
_LONG = 260          # words: longer paragraphs are placed on the pages sentence group by sentence group


def _pieces(u: _Unit) -> list[tuple[str, list[tuple[int, int]]]]:
    """A long paragraph split into sentence groups of ~150 words, each with its own marks, so the
    part of it on the next page is filed under that page."""
    text = u.text
    if len(text.split()) <= _LONG:
        return [(text, u.marks)]
    in_mark = [False] * (len(text) + 1)
    for a, b in u.marks:
        for i in range(a, b):
            in_mark[i] = True
    cuts, count, last = [], 0, 0
    for m in _SENTENCE_GAP.finditer(text):
        count += 1
        if count < 150:
            continue
        i = m.start() - 1
        while i >= 0 and (in_mark[i] or text[i] in "\"'”’)]"):
            i -= 1
        nxt = text[m.end():m.end() + 1]
        if i >= 0 and text[i] in ".!?" and nxt and (nxt.isupper() or nxt in "\"“‘("):
            cuts.append(m.end())
            count = 0
    if not cuts:
        return [(text, u.marks)]
    out = []
    for a, b in zip([0] + cuts, cuts + [len(text)]):
        out.append((text[a:b], [(max(x, a) - a, min(y, b) - a) for x, y in u.marks if y > a and x < b]))
    return out


_INVISIBLE = re.compile("[­​‌‍⁠﻿]")


def _tidy(s: str) -> str:
    return pdf_text._clean_block(_INVISIBLE.sub("", re.sub(r"[\s ]+", " ", s)))


def _strip(text: str, marks: list[tuple[int, int]]) -> str:
    out, pos = [], 0
    for a, b in marks:
        out.append(text[pos:a])
        pos = b
    out.append(text[pos:])
    s = "".join(out)
    return re.sub(r"\s+([,.;:!?)])", r"\1", s)          # "word ." left where a mark was


# ------------------------------------------------------------------ the rendition

def _signature(path: str) -> str:
    if os.path.isdir(path):
        size, mtime = 0, 0.0
        for root, _, files in os.walk(path):
            for f in files:
                try:
                    st = os.stat(os.path.join(root, f))
                except OSError:
                    continue
                size += st.st_size
                mtime = max(mtime, st.st_mtime)
    else:
        st = os.stat(path)
        size, mtime = st.st_size, st.st_mtime
    key = f"{os.path.realpath(path)}|{size}|{mtime}|{RENDITION_VERSION}|{sorted(LAYOUT.items())}|{fitz.VersionBind}"
    return hashlib.sha1(key.encode()).hexdigest()[:20]


def _zip_folder(folder: str, out: str) -> None:
    """MuPDF only opens zipped EPUBs; Apple Books keeps them unpacked."""
    with zipfile.ZipFile(out, "w") as z:
        mt = os.path.join(folder, "mimetype")
        z.writestr(zipfile.ZipInfo("mimetype"), open(mt, "rb").read() if os.path.isfile(mt) else b"application/epub+zip")
        for root, dirs, files in os.walk(folder):
            dirs.sort()
            for f in sorted(files):
                p = os.path.join(root, f)
                rel = os.path.relpath(p, folder).replace(os.sep, "/")
                if rel != "mimetype":
                    z.write(p, rel, compress_type=zipfile.ZIP_DEFLATED)


def _valid_toc(toc: list) -> list:
    """set_toc wants levels that start at 1 and never jump down more than one step."""
    out, prev = [], 0
    for lvl, title, page, *_ in toc:
        if not isinstance(page, int) or page < 1:
            continue
        lvl = max(1, min(int(lvl), prev + 1))
        out.append([lvl, str(title), page])
        prev = lvl
    return out


def _make_rendition(src: str, out: str, title: str, author: str,
                    progress: Callable[[str], None] | None) -> None:
    tmp_epub = None
    if os.path.isdir(src):
        tmp_epub = out + ".epub.tmp"
        _zip_folder(src, tmp_epub)
        src = tmp_epub
    try:
        if progress:
            progress("Laying out the book…")
        try:
            book = fitz.open(src, filetype="epub")
        except Exception as e:  # noqa: BLE001
            raise EpubError(f"That EPUB couldn't be opened: {e}") from e
        book.layout(**LAYOUT)
        toc = _valid_toc(book.get_toc(simple=True))
        if progress:
            progress(f"Laying out {book.page_count} pages…")
        pdf = fitz.open("pdf", book.convert_to_pdf())
        book.close()
        if toc:
            try:
                pdf.set_toc(toc)
            except Exception:  # noqa: BLE001 — chapters are a nicety in the rendition itself
                pass
        pdf.set_metadata({"title": title, "author": author, "producer": "Narrate"})
        tmp = out + ".tmp"
        pdf.save(tmp, garbage=3, deflate=True)
        pdf.close()
        os.replace(tmp, out)
    finally:
        if tmp_epub and os.path.exists(tmp_epub):
            os.remove(tmp_epub)


# ------------------------------------------------------------------ extract

def display_title(book_title: str, path: str) -> str:
    """The book's own title when it has a real one ("Philosophy For Dummies"), else the file's name."""
    t = re.sub(r"\s+", " ", book_title or "").strip()
    if not re.search(r"[A-Za-z]{2}", t) or t.lower() in {"unknown", "untitled", "title", "book", "ebook"}:
        return os.path.splitext(os.path.basename(path.rstrip("/")))[0]
    if len(t) > 70 and ":" in t:
        t = t.split(":", 1)[0].strip()             # keep the title, drop a long subtitle
    return t


@dataclass
class Result:
    document: pdf_text.Document
    rendition: str
    title: str
    fixed_layout: bool


def extract(path: str, cache_dir: str, progress: Callable[[str], None] | None = None) -> Result:
    path = path.rstrip("/") if os.path.isdir(path) else path
    if progress:
        progress("Opening the book…")
    pkg = _Package(path)
    try:
        book = _read_package(pkg)
        _check_drm(pkg, book)
        title = display_title(book.title, path)

        os.makedirs(cache_dir, exist_ok=True)
        rendition = os.path.join(cache_dir, _signature(path) + ".pdf")
        if os.path.exists(rendition):
            os.utime(rendition)                    # recently used: kept by the app's cache pruning
        else:
            _make_rendition(path, rendition, book.title or title, book.author, progress)

        # The text, from the book itself.
        units: list[_Unit] = []
        refs: list[tuple[str, str]] = []
        sources: set[str] = set()
        hidden: set[str] = set()
        for name, mt in book.media.items():
            if mt == "text/css" or name.lower().endswith(".css"):
                try:
                    hidden |= _hidden_classes(_decode(pkg.read(name)))
                except KeyError:
                    pass
        last_report = 0.0
        for i, name in enumerate(book.spine):
            if progress and (time.monotonic() - last_report >= 0.1 or i == 0):
                last_report = time.monotonic()
                progress(f"Reading chapter {i + 1} of {len(book.spine)}…", done=i, total=len(book.spine), unit="chapters")
            mt = book.media.get(name, "")
            if mt and "html" not in mt and "xml" not in mt:
                continue                            # an image or PDF straight in the spine
            try:
                root = _parse(pkg.read(name))
            except KeyError:
                continue
            css = _inline_css(root)
            units += _Walker(i, name, root, refs, sources, hidden | _hidden_classes(css) if css else hidden).walk()
        _resolve_notes(units, refs, sources)
    finally:
        pkg.close()

    if progress:
        progress("Finding the pages…", done=len(book.spine), total=len(book.spine), unit="chapters")
    doc = fitz.open(rendition)
    try:
        return _assemble(doc, units, book, title, path, rendition)
    finally:
        doc.close()


def _page_plain(page: fitz.Page) -> str:
    t = page.get_text("text")
    if "\ufffd" in t:
        # Give each unnamed glyph its own code, so the glyph repair below can tell "fi" from "Th".
        try:
            d = pdf_text._page_dict(page)
            t = "\n".join("".join(s["text"] for s in ln["spans"]) for b in d["blocks"] for ln in b.get("lines", []))
        except Exception:  # noqa: BLE001
            pass
    return t


def _find(stream: str, text: str, cursor: int) -> int:
    """Where a piece of text starts in the laid-out pages (from `cursor` on), or -1."""
    norm = _norm(text)
    # The opening letters, else a stretch a little further in (in case the opening is what the
    # layout got wrong: a drop cap, a glyph no repair could name).
    for off in (0, 24, 60):
        key = norm[off:off + 48]
        if len(key) < (4 if off == 0 else 24):
            break
        hit = stream.find(key, cursor, cursor + off + 6000 + 2 * len(key))
        if hit < 0 and len(key) >= 24:
            hit = stream.find(key, cursor, cursor + 400_000)
        if hit >= 0:
            return max(cursor, hit - off)
    return -1


def _assemble(doc: fitz.Document, units: list[_Unit], book: _Book, title: str, path: str,
              rendition: str) -> Result:
    total = doc.page_count
    raw: list[str] = []
    with_images: list[bool] = []
    for page in doc:
        try:
            t = _page_plain(page)
        except Exception:  # noqa: BLE001
            t = ""
        raw.append(t)
        try:
            with_images.append(not t.strip() and bool(page.get_images()))
        except Exception:  # noqa: BLE001
            with_images.append(False)
    # Embedded fonts that draw "Th" or "fi" as one glyph without saying which letters it is would
    # hide those words from the matching; the letters are recovered the way PDFs' are.
    if any(pdf_text._UNREADABLE_CHAR.search(t) for t in raw):
        glyphs = pdf_text._Glyphs(raw)
        raw = [glyphs.fix(t) for t in raw]
    page_text = [_norm(pdf_text._UNREADABLE_CHAR.sub("", t)) for t in raw]
    starts, n = [], 0
    for t in page_text:
        starts.append(n)
        n += len(t)
    stream = "".join(page_text)

    # File every piece of text under the page it starts on, walking the book and the pages together.
    placed: list[tuple[int, _Unit, str, list[tuple[int, int]], bool]] = []   # (page, unit, text, marks, found)
    cursor, page = 0, 0
    for u in units:
        for text, marks in _pieces(u):
            hit = _find(stream, text, cursor)
            found = hit >= 0
            if found:
                page = bisect.bisect_right(starts, hit) - 1
                cursor = hit + max(min(48, len(_norm(text))), int(len(_norm(text)) * 0.8))
            placed.append((page, u, text, marks, found))

    # A chapter MuPDF didn't lay out at all (not in the rendition) isn't in the pages either.
    by_doc: dict[int, list[bool]] = {}
    for _, u, text, _, found in placed:
        if len(_norm(text)) >= 4:
            by_doc.setdefault(u.doc, []).append(found)
    missing = {d for d, f in by_doc.items() if len(f) >= 3 and sum(f) <= len(f) * 0.2}

    clean: list[list[str]] = [[] for _ in range(total)]
    full: list[list[str]] = [[] for _ in range(total)]
    headings: list[tuple[int, str, int]] = []
    words = 0
    for pno, u, text, marks, found in placed:
        if u.doc in missing and not found:
            continue
        literal = _tidy(text)
        spoken = _tidy(_strip(text, marks))
        if u.kind == "pagenum":
            if literal:
                full[pno].append(literal)
            continue
        if literal and not pdf_text._is_noise(literal):
            full[pno].append(literal)
        if u.kind in ("body", "heading") and spoken and not pdf_text._is_noise(spoken):
            clean[pno].append(spoken)
            words += len(spoken.split())
            if u.kind == "heading" and u.level <= 3 and len(spoken) <= 120 and text is u.text:
                headings.append((u.level, spoken, pno + 1))

    outline = pdf_text._bookmark_outline(doc)
    source = "bookmarks" if outline else "none"
    if not outline and headings:
        top = min(lvl for lvl, _, _ in headings)
        entries = [(lvl - top + 1, t, p) for lvl, t, p in headings]
        outline = pdf_text._close_sections(pdf_text._infer_levels(entries), total)
        source = "headings"

    # Pictures with no text are read with OCR by the app — worth it only for a book that *is* pictures
    # (a fixed-layout or scanned EPUB); in an ordinary one they're the cover and illustrations.
    pictures = book.fixed_layout or words < 25 * max(1, total)
    scanned = [i + 1 for i, img in enumerate(with_images) if img and not clean[i]] if pictures else []

    document = pdf_text.Document(name=title + ".epub", path=path, pages=total, page_blocks=clean,
                                 page_blocks_all=full, outline=outline, outline_source=source,
                                 scanned_pages=scanned)
    return Result(document=document, rendition=rendition, title=title, fixed_layout=book.fixed_layout)
