# Product

<!-- impeccable:product-schema 1 -->

## Platform

ios

`ios` is the closest value Impeccable accepts for Apple's design language; the product is a native **macOS** app (SwiftUI + AppKit where needed, e.g. the NSTextView read-along). Follow Apple's macOS Human Interface Guidelines: menu bar commands, keyboard shortcuts, toolbars, windows, popovers, sheets and system materials (Liquid Glass on macOS 26, regular materials on macOS 15) outrank custom styling. Not iOS: pointer and keyboard, no touch targets or tab bars. Requires macOS 15+, Apple Silicon.

## Users

Students and researchers who have to get through assigned readings: course PDFs, JSTOR papers, scanned book chapters, articles behind a university login. They listen to them instead of (or while) reading, often away from the desk, and sometimes follow along on screen with the highlighted text. Distributed free to friends and classmates, not sold.

## Product Purpose

Fenrir turns PDFs, pasted text, web articles and pages behind a login into audiobooks with word-by-word read-along, entirely on the Mac. Success is getting from "I have this reading" to listening with as little ceremony as possible, and the right pages read cleanly: no page numbers, running heads or footnotes in the audio.

## Positioning

Built around the messy sources academic reading actually comes in: the built-in browser keeps university/JSTOR logins and captures page scans by OCR, scanned PDFs are read with on-device text recognition, and chapters or arbitrary page ranges (`6-13, 24-50`) become one audiobook. Everything (speech, OCR, extraction) runs locally, with no account, API key or upload.

## Operating Context

- Sources: PDF (drag onto window or Dock icon), pasted text, a link (article extraction in a hidden web view, falling back to the browser window plus **Capture Page Text**).
- Flow: setup screen (what's open, the voice, Read and Footnotes) → **Generate Audiobook** (⌘↩) → reader opens as soon as the first chunk is ready and plays while the rest generates; skipping ahead reprioritizes synthesis.
- Listening continues off the Mac: AirDrop (⇧⌘D), Share, Export ▸ Save a Copy (⇧⌘E). The finished MP3/M4A/WAV is saved beside the PDF (or in ~/Downloads) with a `.narrate.json` sidecar that restores read-along when the audio is dropped back on the app.
- Rarely changed options (reading speed baked into the file, MP3/M4A/WAV, update checks) live in the Settings window (⌘,), not on the setup screen.
- Updates through Sparkle (daily check, toggle in Settings); releases via `release.sh`, Developer ID signed and notarized.

## Capabilities and Constraints

- Speech: Kokoro-82M via ONNX in an embedded Python engine (JSON lines over stdin/stdout); 16 curated English voices (US/UK), chosen from a grid of colour voice orbs with instant cached samples (⇧⌘V). Voice can change mid-book from the player.
- First launch downloads the ≈340 MB voice model in the background; documents can be opened and set up meanwhile.
- PDF: whole document read once; chapters from bookmarks or detected headings; **Choose Pages…** window (PDFKit) veils unselected pages; **Skip page numbers & footnotes** on by default; **Save Pages as PDF** (⇧⌘S) exports just the chosen pages with chapter bookmarks.
- Player: click any word to jump; space play/pause, ←/→ 10 s, ↑/↓ paragraphs; speed popover 1–3× snapping at 0.5×, type-in 0.25–100×.
- Removed on purpose: High Quality voices (Fish Audio S2 Pro) in 2.7 — slow and not much better. Do not reintroduce.
- Terminology in the UI: Generate Audiobook, Read (what to narrate), Footnotes, Choose Pages…, Save as PDF…, Paste Link, Paste Text, Capture Page Text, Settings…, Export, reader, player.

## Brand Commitments

- Name: Fenrir (formerly Narrate).
- **Fully on-device** is binding: speech, OCR and text extraction never leave the Mac. The only network use is the voice-model download, loading pages the user asks for, and update checks. No accounts, no API keys.
- Voice: release notes are plain, friendly and concrete (what changed, how long it takes, how much space it frees), written for non-technical friends.

## Evidence on Hand

- `samples/sample.pdf`; release notes in `release-notes/` (2.5–2.7); README feature walkthrough.
- No testimonials, user counts, reviews or benchmarks beyond the README's ≈5× real-time speed figure on Apple Silicon. Do not fabricate any.

## Product Principles

1. On-device is not a setting: any feature that would need a server or account is out.
2. Least ceremony to listening: defaults should be right (MP3, 1×, footnotes skipped), setup can happen while models download, and audio starts before generation finishes.
3. Clean audio over complete audio: strip what a human reader would skip (page furniture, footnotes, note marks), with a per-document way to hear everything.
4. Behave like a Mac app: menu commands and shortcuts for every main action, standard windows, files saved where the user expects them.
5. Remove what doesn't earn its weight, as High Quality was.
