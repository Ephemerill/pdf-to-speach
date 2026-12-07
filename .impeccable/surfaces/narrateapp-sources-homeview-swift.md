---
version: 1
slug: "narrateapp-sources-homeview-swift"
primary_target: "NarrateApp/Sources/HomeView.swift"
related_targets: []
---

# Setup screen (HomeView)

Scope: the window Narrate shows before playback: opening a source, choosing what to read, choosing a voice, starting generation. Mode: Operate. The reader/player screen is out of scope and stays as it is.

Audience and job: students and researchers turning a course reading (PDF, JSTOR page, pasted text) into audio. Task: open something, trim it to the chapters they need, start listening. Done in under a minute, mostly with defaults.

Constraints: keep every feature (PDF/link/text sources, browser capture, chapters, page ranges, Choose Pages window, skip footnotes, Save Pages as PDF, voice picker with hover samples, queued generation while voices download, progress and cancel, drop anywhere). Rare options (narration speed, format, update checks) live in a Settings window (⌘,), not on this screen. Native macOS controls; Liquid Glass via Glass.swift helpers.

## Direction contract

THESIS: The chosen voice is the stage: its living orb sits at the centre, so the screen reads "who will read, what they'll read, start". It refuses the category default of a settings-style form of equal-weight sections.
OWN-WORLD: System window background, grouped secondary surfaces, system blue for links, selection and the one prominent button; the voice orb's palette is the only strong colour. Glass chip buttons with popovers for choices; SF Symbols; no custom chrome.
STORY: The visitor sees what is open and how long it runs, sees who will read it (clicking the orb or name changes the voice), adjusts what to read with the Read chip, and presses Generate Audiobook right under it.
FIRST VIEWPORT: Top: document slot (empty: drop target with Open PDF…, Paste Link, Paste Text; loaded: icon, name, "21 of 42 pages · about 1 h 05 min", ×). Then one centred group: 168pt orb (opens the voice picker), voice name 24pt semibold with ⌄, chips "Read: Chapters 2–3 ⌄" and "Footnotes: Skipped ⌄", Generate Audiobook (prominent, ⌘↩) 28pt below them, caption "Saves an MP3 next to the PDF · Settings…". No accent/note line, no hint lines (user: less text). Progress replaces the button in place; the earlier progress ring around the orb is dropped (the orb never reacts to app state, per the user).
FORM: Voice stage, option 7 of 7 on the grounded list, seed:b771ddc8c3b72a94. Signature move: each voice's orb is a shader-lit, swirling body with its own temperament (spin, arms, flicker, haze, breathing) that keeps its own rhythm and only brightens while its own sample plays.
FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance
