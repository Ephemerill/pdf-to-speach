"""Every other kind of file MuPDF can open, laid out into pages and read like a PDF.

Kindle books (DRM-free MOBI/AZW3), FictionBook, XPS, comic archives, plain text, Markdown, SVG and
pictures (a phone photo of a handout, a scanned TIFF) all become a PDF *rendition* in the cache, the
way an EPUB does (see `epub_text`): the app shows that PDF in the page picker and the reader, OCRs
its picture-only pages, and saves pages from it, and the text is read from it by `pdf_text`.

Office documents, RTF, ODT and web pages are laid out by the app instead (Quick Look and WebKit draw
them much more like Word, PowerPoint or a browser would) and arrive here as a ready-made rendition.
"""
from __future__ import annotations

import hashlib
import html
import os
import re
import unicodedata
import zipfile
from typing import Callable

import pymupdf as fitz

from .epub_text import LAYOUT, EpubError

# Bump when the way renditions are made changes, so cached ones are rebuilt.
RENDITION_VERSION = 3

# Laid out by MuPDF to the paperback page EPUBs get.
REFLOW = {
    "mobi": "MOBI", "azw": "Kindle", "azw3": "Kindle", "prc": "MOBI", "pdb": "MOBI",
    "fb2": "FB2", "fbz": "FB2",
    "txt": "Text", "text": "Text", "md": "Markdown", "markdown": "Markdown",
}
# Fixed pages: each page (or picture) is a page.
FIXED = {
    "xps": "XPS", "oxps": "XPS", "cbz": "Comic", "cbr": "Comic", "svg": "SVG",
    "png": "Image", "jpg": "Image", "jpeg": "Image", "gif": "Image", "bmp": "Image", "tif": "Image",
    "tiff": "Image", "webp": "Image", "jxr": "Image", "jp2": "Image", "jpx": "Image", "pnm": "Image",
    "pbm": "Image", "pgm": "Image", "ppm": "Image", "psd": "Image",
}


def kind(path: str) -> str | None:
    """The label for a file this module reads ("MOBI", "Text", …), or None."""
    ext = os.path.splitext(path)[1].lower().lstrip(".")
    return REFLOW.get(ext) or FIXED.get(ext)


def furniture(path: str) -> str:
    """What `pdf_text.extract` should look for to skip in this file's layout."""
    label = REFLOW.get(os.path.splitext(path)[1].lower().lstrip("."))
    return "none" if label in ("Text", "Markdown") else "notes" if label else "print"


def _signature(path: str) -> str:
    st = os.stat(path)
    key = f"{os.path.realpath(path)}|{st.st_size}|{st.st_mtime}|{RENDITION_VERSION}|{sorted(LAYOUT.items())}|{fitz.VersionBind}"
    return hashlib.sha1(key.encode()).hexdigest()[:20]


# ------------------------------------------------------------------ text and Markdown as HTML

_CSS = """
body { font-family: serif; line-height: 1.35; }
h1 { font-size: 1.7em; margin: 0.4em 0 0.5em; }
h2 { font-size: 1.4em; margin: 1em 0 0.4em; }
h3 { font-size: 1.2em; margin: 1em 0 0.3em; }
h4, h5, h6 { font-size: 1.05em; margin: 0.8em 0 0.3em; }
p { margin: 0 0 0.6em; }
li { margin: 0 0 0.3em; }
blockquote { margin: 0.4em 1.2em; font-style: italic; }
pre { font-family: monospace; font-size: 0.85em; white-space: pre-wrap; }
"""


def _decode_bytes(data: bytes) -> str:
    encodings = ("utf-16", "utf-8-sig") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else ("utf-8-sig",)
    for enc in encodings:
        try:
            return data.decode(enc)
        except UnicodeDecodeError:
            pass
    return data.decode("cp1252", errors="replace")


def _decode(data: bytes) -> str:
    """The file's text, made safe for MuPDF's HTML layout: it stops at a NUL, and garbles characters
    beyond the Basic Multilingual Plane (math letters are folded to plain ones, emoji dropped)."""
    text = _decode_bytes(data).replace("\x00", "")
    return re.sub("[\U00010000-\U0010ffff]",
                  lambda m: "".join(c for c in unicodedata.normalize("NFKC", m[0]) if c <= "\uffff"), text)


def text_html(text: str, title: str) -> str:
    """Plain text as paragraphs. Hard-wrapped lines (an email, a Gutenberg book) are joined back up;
    a blank line starts a new paragraph."""
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    paras = [p for p in re.split(r"\n\s*\n", text) if p.strip()]
    body = []
    for p in paras:
        lines = [ln.strip() for ln in p.split("\n")]
        # Short lines in a row (a poem, an address, a list) keep their breaks.
        short = sum(len(ln) < 45 for ln in lines) > len(lines) * 0.6 and len(lines) > 1
        joined = "<br/>".join(html.escape(ln) for ln in lines) if short else html.escape(" ".join(lines))
        body.append(f"<p>{joined}</p>")
    return f"<html><head><title>{html.escape(title)}</title><style>{_CSS}</style></head><body>{''.join(body)}</body></html>"


_MD_INLINE = [
    (re.compile(r"!\[([^\]]*)\]\([^)]*\)"), r""),                    # images: nothing to read
    (re.compile(r"\[([^\]]+)\]\([^)]*\)"), r"\1"),                   # links: their text
    (re.compile(r"&lt;(https?://.+?)&gt;"), r"\1"),
    (re.compile(r"`([^`]+)`"), r"<code>\1</code>"),
    (re.compile(r"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"), r"<b>\2</b>"),
    (re.compile(r"(?<![\w*])\*(?=\S)(.+?)(?<=\S)\*(?![\w*])"), r"<i>\1</i>"),
    (re.compile(r"(?<![\w_])_(?=\S)(.+?)(?<=\S)_(?![\w_])"), r"<i>\1</i>"),
    (re.compile(r"~~(.+?)~~"), r"\1"),
]


def _md_inline(s: str) -> str:
    s = html.escape(s, quote=False)
    for rx, rep in _MD_INLINE:
        s = rx.sub(rep, s)
    return s


def markdown_html(text: str, title: str) -> str:
    """Enough Markdown for a set of notes to look like one: headings (which become chapters),
    paragraphs, lists, quotes and code blocks. Markup characters are never read aloud."""
    text = text.replace("\r\n", "\n")
    # Front matter ("---\ntitle: …\n---") isn't part of the text.
    # It starts with a "key:" line (after any comments); a file that merely opens with a rule keeps its text.
    text = re.sub(r"\A---\n(?=(?:#[^\n]*\n)*[^\s:#][^:\n]*:(?:\s|$)).*?\n---\n", "", text, flags=re.S)
    out: list[str] = []
    para: list[str] = []
    in_code = False
    code: list[str] = []
    list_tag: str | None = None

    def flush():
        nonlocal list_tag
        if para:
            out.append("<p>" + _md_inline(" ".join(para)) + "</p>")
            para.clear()
        if list_tag:
            out.append(f"</{list_tag}>")
            list_tag = None

    for line in text.split("\n"):
        if line.strip().startswith("```") or line.strip().startswith("~~~"):
            if in_code:
                out.append("<pre>" + html.escape("\n".join(code)) + "</pre>")
                code.clear()
                in_code = False
            else:
                flush()
                in_code = True
            continue
        if in_code:
            code.append(line)
            continue
        s = line.strip()
        if not s:
            flush()
            continue
        if m := re.match(r"(#{1,6})\s+(.*?)\s*#*\s*$", s):
            flush()
            n = len(m.group(1))
            out.append(f"<h{n}>{_md_inline(m.group(2))}</h{n}>")
            continue
        if re.match(r"([-*_])\s*(\1\s*){2,}$", s):          # a rule
            flush()
            continue
        if para and re.match(r"(=+|-+)$", s):                # setext heading underline
            n = 1 if s[0] == "=" else 2
            out.append(f"<h{n}>{_md_inline(' '.join(para))}</h{n}>")
            para.clear()
            continue
        if m := re.match(r"(?:[-*+]|\d+[.)])\s+(.*)", s):
            tag = "ol" if s[0].isdigit() else "ul"
            if para:
                out.append("<p>" + _md_inline(" ".join(para)) + "</p>")
                para.clear()
            if list_tag != tag:
                if list_tag:
                    out.append(f"</{list_tag}>")
                out.append(f"<{tag}>")
                list_tag = tag
            item = re.sub(r"^\[[ xX]\]\s*", "", m.group(1))   # task-list boxes
            out.append(f"<li>{_md_inline(item)}</li>")
            continue
        if s.startswith(">"):
            flush()
            out.append(f"<blockquote>{_md_inline(s.lstrip('> '))}</blockquote>")
            continue
        if s.startswith("|") and s.endswith("|"):
            if re.match(r"\|[\s:|-]+\|$", s):
                continue                                     # a table's header rule
            flush()
            cells = [c.strip() for c in s.strip("|").split("|")]
            out.append("<p>" + _md_inline(", ".join(c for c in cells if c)) + "</p>")
            continue
        if list_tag and line.startswith(("  ", "\t")):
            out[-1] = out[-1][:-5] + " " + _md_inline(s) + "</li>"   # a list item running on
            continue
        if list_tag:
            flush()
        para.append(s)
    if in_code:
        out.append("<pre>" + html.escape("\n".join(code)) + "</pre>")
    flush()
    return f"<html><head><title>{html.escape(title)}</title><style>{_CSS}</style></head><body>{''.join(out)}</body></html>"


# ------------------------------------------------------------------ the rendition

def _open(path: str) -> fitz.Document:
    ext = os.path.splitext(path)[1].lower().lstrip(".")
    title = os.path.splitext(os.path.basename(path))[0]
    if ext in ("txt", "text", "md", "markdown"):
        with open(path, "rb") as f:
            text = _decode(f.read())
        page = markdown_html(text, title) if ext in ("md", "markdown") else text_html(text, title)
        return fitz.open(stream=page.encode("utf-8"), filetype="html")
    if ext in ("azw", "azw3", "prc", "pdb"):
        return fitz.open(path, filetype="mobi")
    if ext == "fbz":                       # a zipped FictionBook: MuPDF wants the book inside
        with zipfile.ZipFile(path) as z:
            inside = next(n for n in z.namelist() if n.lower().endswith(".fb2"))
            return fitz.open(stream=z.read(inside), filetype="fb2")
    return fitz.open(path)


def _kindle_encrypted(path: str) -> bool:
    """A Mobipocket or Kindle file whose text is encrypted. MuPDF reads those as noise without
    complaining, so ask the file: the first record's encryption field is 0 in a book without DRM."""
    try:
        with open(path, "rb") as f:
            head = f.read(82)
            if head.startswith(b"\xeaDRMION"):          # the newer Kindle format, protected
                return True
            # Only BOOKMOBI: an old PalmDoc (TEXtREAd) keeps the reading position in that field.
            if len(head) < 82 or head[60:68] != b"BOOKMOBI":
                return False
            f.seek(int.from_bytes(head[78:82], "big") + 12)
            return int.from_bytes(f.read(2), "big") != 0
    except OSError:
        return False


def rendition(path: str, cache_dir: str, progress: Callable[[str], None] | None = None) -> str:
    """The file laid out as a PDF in the cache (made once, then reused while the file is unchanged)."""
    os.makedirs(cache_dir, exist_ok=True)
    out = os.path.join(cache_dir, _signature(path) + ".pdf")
    if os.path.exists(out):
        os.utime(out)                              # recently used: kept by the app's cache pruning
        return out
    label = kind(path) or "file"
    if _kindle_encrypted(path):
        raise EpubError("That book is copy-protected (DRM), so it can't be read aloud.")
    if progress:
        progress("Laying out the pages…")
    try:
        src = _open(path)
    except Exception as e:  # noqa: BLE001
        raise EpubError(f"That {label} file couldn't be opened: {e}") from e
    try:
        if src.needs_pass:
            raise EpubError(f"That {label} file is password-protected.")
        if src.is_reflowable:
            src.layout(**LAYOUT)
        toc = []
        try:
            toc = src.get_toc(simple=True)
        except Exception:  # noqa: BLE001
            pass
        if progress and src.page_count > 20:
            progress(f"Laying out {src.page_count} pages…")
        pdf = fitz.open("pdf", src.convert_to_pdf())
    except EpubError:
        raise
    except Exception as e:  # noqa: BLE001
        msg = str(e)
        if "drm" in msg.lower() or "encrypt" in msg.lower():
            raise EpubError("That book is copy-protected (DRM), so it can't be read aloud.") from e
        raise EpubError(f"That {label} file couldn't be laid out: {msg}") from e
    finally:
        src.close()
    if toc:
        from .epub_text import _valid_toc
        try:
            pdf.set_toc(_valid_toc(toc))
        except Exception:  # noqa: BLE001
            pass
    pdf.set_metadata({"title": os.path.splitext(os.path.basename(path))[0], "producer": "Narrate"})
    tmp = out + ".tmp"
    pdf.save(tmp, garbage=3, deflate=True)
    pdf.close()
    os.replace(tmp, out)
    return out
