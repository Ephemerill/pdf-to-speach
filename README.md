# Fenrir

*(Formerly Narrate. The app is named after its deep, steady narrator voice.)*

Turn PDFs, EPUBs, Word and PowerPoint files, pasted text, web articles, or papers behind a login (JSTOR, university proxies…) into
audiobooks — and read along with word-by-word highlighting. A native Mac app; everything
runs on your machine. No accounts, no API keys, nothing leaves the Mac.

- **Speech:** [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) via ONNX — the best-sounding
  open TTS model that runs comfortably on a laptop (≈5× faster than real time on Apple Silicon).
  16 curated English voices (US/UK, graded by quality) with instant samples.
- **OCR:** macOS Vision — reads page scans (JSTOR's reader), screenshots, anything on screen.
- **Output:** MP3 (default), M4A or WAV, kept in Fenrir's own folder
  (`~/Library/Application Support/Narrate/Audiobooks`, cleared once a book has gone 14 days unopened, adjustable in Settings)
  with a `.narrate.json` sidecar (text + word timings). Export either one to keep it; drop the
  exported audio (with its JSON beside it) back on the app later to resume read-along.

## Install

**[Download Fenrir.dmg](https://github.com/Ephemerill/pdf-to-speach/releases/latest/download/Fenrir.dmg)**
(all versions: [Releases](https://github.com/Ephemerill/pdf-to-speach/releases)), open it, drag **Fenrir** onto **Applications**. Done — the
app is self-contained (a Swift/SwiftUI front end with a relocatable Python runtime and the Kokoro
engine embedded in the bundle); nobody needs Python installed.

First launch downloads the voice model (≈340 MB, once) into `~/Library/Application Support/Narrate/`
in the background — documents can be opened and set up meanwhile; *Generate* starts once it's in.
Requires macOS 15+ and an Apple Silicon Mac (an Intel build can be made with `ARCH=x86_64`).
`ffmpeg` (Homebrew) is optional — it enables M4A and slightly better MP3s.

Since 2.5 releases are signed with a Developer ID and notarized, so the DMG opens without warnings.

## Build

```sh
./build.sh            # → dist/Fenrir.app            (what you run while developing)
./build.sh --swift    #   rebuild just the Swift side (seconds)
./build.sh --dmg      # → dist/Fenrir-2.0-arm64.dmg   (what you give to people)
```

Needs Xcode (or the Command Line Tools) for `swiftc`; there is no Xcode project, the script compiles
the sources directly. The first full build downloads a relocatable Python and the engine's wheels
into `build/` (cached afterwards).

**Publishing a release** (signed, notarized, and announced to existing installs through Sparkle):

```sh
# bump CFBundleShortVersionString + CFBundleVersion in NarrateApp/Resources/Info.plist,
# write release-notes/<version>.md, commit, then:
./release.sh
```

`release.sh` builds with the Developer ID, notarizes and staples the app and the DMG, EdDSA-signs the
update zip, creates the GitHub Release (`Fenrir.dmg`, a `Narrate.dmg` copy for old links, `Fenrir.zip`) and adds the update to
`appcast.xml` on the `gh-pages` branch, which GitHub Pages serves at the app's `SUFeedURL`. One-time
setup on the release Mac: the *Developer ID Application* certificate in the keychain,
`xcrun notarytool store-credentials narrate --apple-id … --team-id 86L5N846P4`, and the Sparkle key
(`build/sparkle-*/bin/generate_keys --account narrate` — back it up with `-x`; losing it means existing
installs can't verify future updates). `dist/` is not committed. The GitHub Actions workflow only
builds an unsigned DMG on demand (*Actions ▸ Build ▸ Run workflow*).

## Using it

1. **PDF** — drop it on the window (or the Dock icon), or *Open…*. Every page is read once,
   and the file's chapters are found (from its bookmarks, or detected from headings when it has
   none). In the **Read** popover, tick the chapters you want, type page ranges (`6-13, 24-50` — as
   many as you like in one audiobook), or open **Choose in PDF…** to flip through the PDF itself: pages that won't be
   narrated are veiled, and Start Here / End Here marks a run of pages while you scroll. The word
   count, the preview and the reader only ever show what's selected.

   **EPUB** works the same way (a `.epub` file, or one of Apple Books' unpacked `.epub` folders).
   The book is laid out once as a 6×9" paperback, so it has pages to choose, a Choose Pages view
   and Save as PDF like any PDF; that layout is cached in `~/Library/Caches/Narrate/Books` (unused
   ones go after two weeks). The text itself comes from the book's own markup, so footnotes,
   endnotes, note marks, captions and print page numbers are known exactly rather than guessed,
   and each paragraph is narrated whole from the page it starts on. Chapters come from the book's
   table of contents. Copy-protected (DRM) EPUBs, such as Apple Books purchases, can't be read and say so.
   While an audiobook generates, the reader's subtitle shows how fast: "generating at 5.4× real time".

   **Everything else** is laid out into pages the same way and then handled like a PDF:
   - *Word, PowerPoint and Excel* (`.docx .doc .pptx .ppt .xlsx .xls`) go through Quick Look (the
     converter Finder's preview uses) and WebKit, so they look as they do in Office: a page per
     slide at the slide's size, with its pictures and backgrounds; Letter pages for documents. On
     slides, small print at the bottom is read, not taken for footnotes.
   - *RTF, RTFD, OpenDocument text* are paginated by the text system, as TextEdit prints them;
     *web pages saved to disk* (`.html`, `.webarchive`) are printed by WebKit, only drawn: their
     scripts don't run and nothing is fetched from the network. (Office previews are drawn the same way.)
   - *Kindle books without DRM* (`.mobi .azw3`), *FictionBook*, *XPS*, *comic archives*, *plain
     text* and *Markdown* (headings become chapters, markup is never read aloud) are laid out by
     MuPDF in the engine.
   - *Pictures* (PNG, JPEG, TIFF, HEIC…) become a page each and are read with OCR.

   All of these renditions are cached with the EPUB layouts. Links to Word/PowerPoint/Excel files
   download and open too. Keynote, Pages and Numbers files need exporting first (to PDF or Office).
2. **Text** — press ⌘V on the start screen: text on the clipboard becomes the document (blank lines
   separate paragraphs). Fenrir tells a link from text by how it looks: a lone web address is a
   link, anything else is text.
3. **Link** — ⌘V with a link on the clipboard (or drag a link in) and Fenrir reads the article: the page loads in a
   hidden web view and a Reader-style extractor pulls out the body text — no menus, ads, share bars,
   comments, footnote markers or endnotes — plus the title and author. Links straight to a PDF or EPUB are
   downloaded to `~/Downloads` and opened like any other. If there's no article to be had (a login
   wall, a bot check, JSTOR's page scans), the built-in browser window opens on that page instead
   (*File ▸ Open in Browser…*, ⇧⌘B, opens it directly):
   sign in if asked (logins stick between runs), get the article on screen, then hit **Capture Page
   Text**. Capture tries, in order: page-scan images → OCR (JSTOR's viewer), the article's text,
   then scroll-and-screenshot → OCR. Running headers, page numbers and footnotes are stripped.
4. The voice sits in the middle of the window as a living orb: each of the sixteen voices has its
   own colours and its own way of swirling and glowing. Click the orb to open a document, or drop one
   anywhere on the window. While it's read in, the orb opens into a ring that fills page by page;
   when it's done the ring closes back into the orb, which beats like a heart, and the Generate
   button comes up. Click the voice's name (or ⇧⌘V) for the grid of all
   sixteen — hover one to hear it, click to choose. Previews are instant because samples are rendered
   once in the background and cached. Under the orb, **Read** chooses the chapters or pages and
   **Footnotes** whether page numbers, running heads, footnotes and note marks are skipped (the
   default, detected from the page layout). **Generate Audiobook** (⌘↩) starts it.
   File format, storage and update checks are in Settings (the gear in the toolbar, or ⌘,); M4A by
   default. Audiobooks are made at the voice's own pace; the player's speed control speeds them up.
   Only want a chapter or two as a file, not read aloud? With some pages chosen, **Save as PDF…** in
   the *Read* popover (or *File ▸ Save Pages as PDF…*, ⇧⌘S) writes just those pages as a new PDF,
   with bookmarks for the chapters in it — before narrating, or from *Export* in the reader while it runs.
5. The reader opens as soon as the first chunk is synthesized and plays while the rest generates in
   the background. Skip anywhere — the engine synthesizes that part next, then fills in the gaps.
   Beside speed reading (⌘R) in the player, **Original document** (⌘D) shows the real pages — the
   PDF, the EPUB's layout, the slides — with the spoken word highlighted on the page; it follows the
   voice, steps aside for ten seconds when you scroll, and clicking a word plays from there. The
   narration's words are matched to the page text (skipping what isn't read: notes, page numbers,
   running heads), so text read from a scan with OCR only keeps its page in view.
   The finished file (and its sidecar) is written once everything is done.
6. Change voice mid-book from the voice button at the left of the player: the new voice
   is generated from where you are and takes over at the next pause (a couple of seconds); the rest
   is redone in the background and the finished file is the new voice's.
   Click any word to jump there; `space` play/pause, `←`/`→` skip 10 s, `↑`/`↓` paragraphs. The speed
   button opens a 1–3× slider that clicks into place every 0.5×; click the number in it to type any
   speed from 0.25× to 10×. Changing speed doesn't interrupt the narration, and the listening time
   shown follows it. The text follows the narration; scroll and it steps aside until the spoken word
   comes back into view. The **speed reading** button next to the speed (⌘R) shows one word at a
   time instead, in step with the voice, each placed so its red focus letter never moves.
7. To carry on listening on your phone: **AirDrop** in the toolbar (⇧⌘D) sends the MP3 straight to
   your iPhone or iPad, **Share** offers Messages/Mail/Notes etc., and **Export ▸ Export Audio…**
   (⇧⌘E) saves the MP3 anywhere — e.g. iCloud Drive for the Files app. *Export Read-Along Data (JSON)…*
   saves the text and word timings.
8. Updates come through [Sparkle](https://sparkle-project.org): Fenrir checks the appcast once a
   day (toggle under *Options*) and offers the update with its release notes; *Fenrir ▸ Check for
   Updates…* checks right away.
9. **Pronunciation.** Scholarly shorthand is read in full ("pp. 12–15", "Deut 20:16–18",
   "Henry VIII"). For a word the voice gets wrong, open *Edit ▸ Pronunciations…* (⇧⌘R), the Pronunciations button in Settings or in the reader's toolbar, or right-click
   it in the reader and type how it sounds ("YAH-way"). The **Biblical Pack** tab of the same window
   has a switch for about 18,000 Bible, theology and church-history pronunciations; your own words still win.
   With the pack on, a printed chapter start ("2:1") is read as "Chapter 2".

## Layout

```
build.sh                        builds dist/Fenrir.app (Swift + embedded Python + icon + signing)
NarrateApp/Sources/
  NarrateApp.swift              app entry, windows, menu commands, Finder open-with
  AppModel.swift                all state: setup, documents, generation, reader
  HomeView.swift                start screen: the orb (opens a file; ring while reading in), ⌘V, Read/Footnotes, Generate
  SettingsView.swift            Settings window (format, low power, storage, updates)
  ReaderView.swift              reader screen + player bar
  ReadAlongTextView.swift       NSTextView-based read-along with word highlighting
  PagePicker.swift              the Choose Pages window (PDFKit viewer, chapters, page ranges)
  Browser.swift                 the WKWebView behind links (hidden loads, PDF downloads) + its window
  Article.swift                 Reader-style article extraction (runs in the page as JS)
  Capture.swift                 page images / article text / screenshots → Vision OCR → paragraphs
  Engine.swift                  JSON-lines bridge to the Python engine subprocess
  ModelPack.swift               background, resumable model downloads (the Kokoro voices)
  VoiceViews.swift              voice download status, reader voice switcher
  SpeedControl.swift            the player's speed button + slider/type-in popover
  PDFTrim.swift                 Save Pages as PDF (PDFKit)
  DocumentTypes.swift           every readable file type, and who lays it out into pages
  WebRendition.swift            Office/RTF/web pages → PDF via Quick Look + WebKit (or the text system)
  DocumentReadView.swift        the reader's Original document view (PDFKit, word highlight, follow, click-to-play)
  WordLocator.swift             finds each spoken word on the PDF's pages
  Player.swift                  AVPlayer-based streaming player + voice sample player
  Models.swift                  voices, documents, narration + sidecar format
  Glass.swift                   Liquid Glass (macOS 26) / material (macOS 15) styling helpers
  VoiceOrb.swift                voice orbs (per-voice colours + temperament) and the picker popover
NarrateApp/Shaders/VoiceOrb.metal  the orb shader (swirl, inner light), compiled to default.metallib by build.sh
  Updater.swift                 Sparkle updater (appcast on gh-pages)
NarrateApp/Resources/           Info.plist, icon generator
engine/narrate_engine.py        the Python side: stdin/stdout JSON server (streams chunks, honours skip-ahead)
engine/narrate/tts.py           Kokoro engine, chunking, word timings, encoding
engine/narrate/pdf_text.py      PDF text extraction (per page) + cleanup + footnote/page-number detection + chapter outline
engine/narrate/epub_text.py     EPUB: DRM check, cached PDF layout (MuPDF), text/notes from the XHTML, paragraphs → pages
engine/narrate/formats.py       MOBI/AZW3, FB2, XPS, comics, text, Markdown, pictures → cached PDF layout (MuPDF)
release.sh                      signed + notarized release, GitHub Release, Sparkle appcast
legacy/                         the original pywebview version (kept for reference)
```

Diagnostics: *Help ▸ Show Engine Log* reveals `engine.log`; the Swift side logs to the unified log
under subsystem `com.narrate.app` (`log stream --predicate 'subsystem == "com.narrate.app"' --info`).
