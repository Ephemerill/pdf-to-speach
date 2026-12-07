---
name: Narrate
description: A native Mac app that turns readings into audiobooks, staged around the voice that will read them.
colors:
  system-blue: "#007AFF"
  on-accent: "#FFFFFF"
  window-background: "#ECECEC"
  label: "rgba(0, 0, 0, 0.85)"
  secondary-label: "rgba(0, 0, 0, 0.5)"
  tertiary-label: "rgba(0, 0, 0, 0.26)"
  quaternary-label: "rgba(0, 0, 0, 0.1)"
  fill-drop: "rgba(0, 0, 0, 0.025)"
  fill-panel: "rgba(0, 0, 0, 0.04)"
  fill-card: "rgba(0, 0, 0, 0.05)"
  fill-hover: "rgba(0, 0, 0, 0.07)"
  stroke-drop: "rgba(0, 0, 0, 0.16)"
  reading-highlight-light: "rgba(255, 204, 0, 0.55)"
  reading-highlight-dark: "rgba(255, 159, 10, 0.6)"
  status-success: "#34C759"
  status-warning: "#FF9500"
  status-error: "#FF3B30"
  page-veil: "rgba(0, 0, 0, 0.42)"
  orb-heart: "#FF6B8A"
  orb-bella: "#E255C7"
  orb-nicole: "#9B8CFF"
  orb-emma: "#3FB8A8"
  orb-aoede: "#3D9BFF"
  orb-kore: "#4FD4A0"
  orb-sarah: "#FFB347"
  orb-fenrir: "#4C4CFF"
  orb-michael: "#5A8FCC"
  orb-puck: "#A8E63D"
  orb-isabella: "#B060C8"
  orb-george: "#3A5BA0"
  orb-fable: "#F2953A"
  orb-echo: "#4B7C8C"
  orb-lewis: "#C4553A"
  orb-daniel: "#3E4E6E"
typography:
  display:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "24px"
    fontWeight: 600
    letterSpacing: "-0.2px"
  numeral:
    fontFamily: "SF Pro Rounded, ui-rounded, -apple-system, sans-serif"
    fontSize: "34px"
    fontWeight: 600
    fontFeature: "tnum"
  title:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "15px"
    fontWeight: 600
  headline:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "13px"
    fontWeight: 700
  body:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "13px"
    fontWeight: 400
  label:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "12px"
    fontWeight: 400
  caption:
    fontFamily: "SF Pro, -apple-system, system-ui, sans-serif"
    fontSize: "10px"
    fontWeight: 400
  reading:
    fontFamily: "New York, ui-serif, Georgia, serif"
    fontSize: "18.5px"
    fontWeight: 400
    lineHeight: 1.32
rounded:
  editor: "8px"
  control: "10px"
  card: "12px"
  panel: "14px"
  progress: "16px"
  player: "24px"
  capsule: "9999px"
spacing:
  tight: "4px"
  inline: "6px"
  control-gap: "8px"
  chip-gap: "10px"
  stack: "12px"
  card: "14px"
  popover: "16px"
  orb-to-name: "18px"
  window-margin: "24px"
  stage-to-action: "28px"
components:
  button-generate:
    backgroundColor: "{colors.system-blue}"
    textColor: "{colors.on-accent}"
    rounded: "{rounded.capsule}"
    padding: "2px 12px"
    width: "320px"
  button-generate-disabled:
    backgroundColor: "{colors.fill-hover}"
    textColor: "{colors.tertiary-label}"
    rounded: "{rounded.capsule}"
  chip-glass:
    textColor: "{colors.label}"
    typography: "{typography.label}"
    rounded: "{rounded.capsule}"
    padding: "0 4px"
  document-card:
    backgroundColor: "{colors.fill-card}"
    textColor: "{colors.label}"
    rounded: "{rounded.card}"
    padding: "12px 14px"
  drop-zone:
    backgroundColor: "{colors.fill-drop}"
    textColor: "{colors.label}"
    rounded: "{rounded.panel}"
    padding: "26px 0"
  entry-panel:
    backgroundColor: "{colors.fill-panel}"
    rounded: "{rounded.panel}"
    padding: "16px"
  progress-card:
    textColor: "{colors.secondary-label}"
    typography: "{typography.label}"
    rounded: "{rounded.progress}"
    padding: "12px 16px"
    width: "440px"
  voice-orb-stage:
    rounded: "{rounded.capsule}"
    size: "168px"
  voice-orb-stage-compact:
    rounded: "{rounded.capsule}"
    size: "128px"
  voice-orb-picker:
    rounded: "{rounded.capsule}"
    size: "72px"
  voice-orb-player:
    rounded: "{rounded.capsule}"
    size: "26px"
  voice-picker-tile:
    rounded: "{rounded.panel}"
    width: "104px"
    padding: "8px 0"
  voice-picker-tile-hover:
    backgroundColor: "{colors.fill-card}"
  player-bar:
    rounded: "{rounded.player}"
    height: "96px"
    width: "1000px"
    padding: "0 20px"
  play-button:
    backgroundColor: "{colors.system-blue}"
    textColor: "{colors.on-accent}"
    rounded: "{rounded.capsule}"
    size: "44px"
  speed-button:
    textColor: "{colors.label}"
    rounded: "{rounded.capsule}"
    padding: "5px 10px"
  toast:
    typography: "{typography.label}"
    rounded: "{rounded.card}"
    padding: "9px 14px"
---

# Design System: Narrate

## Overview

**Creative North Star: "The Voice Stage"**

Narrate is a plain Mac window with one living thing in it. Everything that frames the work (window background, grouped surfaces, labels, buttons, popovers) is stock macOS: system semantic colours, SF, SF Symbols, Liquid Glass on macOS 26 and regular materials on macOS 15. Against that quiet frame, the chosen voice sits at the centre of the setup screen as a shader-lit orb that swirls in its own colours and its own temperament. The screen reads in one line: what's open, who will read it, what to read, start.

The system is spare on purpose. The setup window is 560 × 780pt and holds a source slot at the top, then one centred group (orb, voice name, two choice chips, one prominent Generate Audiobook button, one caption line). There are no hint lines, notes or section headers on that screen; choices live behind glass chips that open popovers, and anything rarely changed lives in the Settings window (⌘,). The reader swaps the stage for a book: a centred serif column with the spoken word highlighted, and a glass player bar floating over it.

The incumbent world refuses a settings-style form of equal-weight sections, and it refuses custom chrome: no brand accent, no bespoke buttons where a system or glass style exists.

**Key Characteristics:**
- Stock macOS frame; the voice orb's palette is the only strong colour.
- One prominent button per moment, in the system accent.
- Choices as glass chips with popovers; rare options in Settings (⌘,).
- SF everywhere in the interface; New York only for the text being read.
- Orbs keep their own rhythm: they never follow the pointer or react to the app, and brighten only while their own sample plays.
- Less text on the setup screen: every line has to earn its place.

## Colors

A neutral system frame with sixteen saturated voice palettes, of which exactly one is on screen at a time outside the voice picker.

### Primary
- **System Accent Blue** (system-blue): the system accent (`Color.accentColor`, no custom asset, so it follows the user's macOS accent and is blue by default; renders #0A84FF in dark appearance). Used for the one prominent button (Generate Audiobook, Open PDF… in the empty state, Done in Choose Pages), the player's play/pause circle, the selected ring in the voice picker, the drop-target stroke and tint, the speed slider fill, the half-tick on partly selected chapters, and the generated-audio marks under the scrubber (35% opacity).

### Neutral
- **Window Background** (window-background): `.background` on every screen; #1E1E1E in dark appearance (sampled from the built screen).
- **Label / Secondary / Tertiary / Quaternary** (label, secondary-label, tertiary-label, quaternary-label): system label colours. Secondary carries meta lines, chip labels ("Read", "Footnotes"), captions and words already read in the reader; tertiary carries close glyphs, page numbers in chapter lists and placeholder text; quaternary only the "·" separator in the save caption.
- **Quiet Fills** (fill-drop, fill-panel, fill-card, fill-hover): `Color.primary` at 2.5%, 4%, 5% and 6–7%, so they invert with the appearance. Drop zone, entry and busy panels, the document card and picker hover, and hover capsules respectively.
- **Drop Stroke** (stroke-drop): `Color.primary` at 16%, the dashed 1.5pt border of the empty drop zone (dash 6, gap 5).

### Tertiary: the voice palettes
- **Voice Orb Palettes** (orb-heart … orb-daniel): each of the 16 voices owns a four-stop palette (deep, base, light, near-white cloud); the frontmatter records the base tone, the sidecar the full ramp and temperament. Heart is the default: a warm rose (#FF6B8A base). The base tone also colours the orb's light spill (a shadow of the base at 28%, 55% while its sample plays).

### Functional
- **Reading Highlight** (reading-highlight-light, reading-highlight-dark): the spoken word's background. System yellow at 55% in light appearance, system orange at 60% in dark.
- **Status** (status-success, status-warning, status-error): system green, orange and red, used only for state: the Ready dot and A-grade badge, success and warning toast icons, the download-failed triangle, the engine-error dot.
- **Page Veil** (page-veil): black at 42% over pages that won't be narrated in Choose Pages, with a "Not narrated" badge on black at 55%.

### Named Rules
**The One Voice of Colour Rule.** The orb's palette is the only strong colour on any screen. Everything else is a system semantic colour, and the system accent appears only on the one prominent control and on selection. Status colours mark state and never decorate.

**The No Brand Accent Rule.** There is no custom accent asset. The accent is whatever the user chose in System Settings; never hard-code a blue.

## Typography

**Interface Font:** SF Pro (the system font, via SwiftUI text styles)
**Reading Font:** New York (the system font's serif design, `NSFont.systemFont(ofSize: 18.5)` with `.serif` design)
**Numeral Font:** SF Pro Rounded, only for the large speed readout

**Character:** The interface speaks in the system's own voice at macOS text-style sizes; the book being read gets a bookish serif at a comfortable reading size, so the two never blur.

### Hierarchy
- **Display** (600, 24px, −0.2 tracking): the voice name under the orb. One per screen.
- **Numeral** (600, 34px, rounded, tabular): the speed readout in the speed popover, which turns into a type-in field.
- **Title** (600, 15px, `.title3`): the empty drop zone's one line ("Drop a PDF or a link here"); "Something went wrong" in the error sheet uses `.title2`.
- **Headline** (700, 13px, `.headline`): the document name, popover and panel headers ("What to read", "Read a web page").
- **Body** (400, 13px, `.body`): default control text; Generate Audiobook uses it at semibold.
- **Label** (400, 12px, `.callout`): chips (value at medium weight), document meta, toasts, progress text, picker names. Numbers that change use monospaced digits and numeric content transitions.
- **Caption** (400, 10px, `.caption`): the save caption, popover explanations, scrubber times.
- **Reading** (400, 18.5px, line height 1.32, paragraph spacing 15pt): the read-along text, column capped at a 720pt measure.

### Named Rules
**The Two Faces Rule.** SF for everything the app says; New York only for the words being narrated. Never set interface text in the serif or reading text in SF.

**The Default Sizes Rule.** Use SwiftUI text styles (`.headline`, `.callout`, `.caption`) rather than fixed sizes; the explicit sizes above (24, 34, 18.5) are the only exceptions, each for a single element.

## Layout

The setup window defaults to 560 × 780pt (minimum 520 × 600) and is a single vertical column: the source slot pinned 16pt from the top with 24pt side margins, then a flexible spacer, then the voice group, then another flexible spacer, so the voice group floats in the middle of whatever height remains. Inside the group: orb, 18pt to the name, 24pt to the chips (10pt apart), 28pt to Generate Audiobook (max 320pt wide), 10pt to the caption.

Below 720pt of window height the layout goes compact: the orb drops from 168pt to 128pt and the minimum spacers from 24pt to 12pt.

Opening the reader grows the window around its centre to at least 1120 × 800pt (and shrinks back to 560 × 780 on return). The reader text is a centred column, max 720pt wide with at least 44pt side insets and 40pt top inset, with the player bar's height plus 24pt reserved underneath. Choose Pages is a separate 1180 × 820 window: a 116pt thumbnail strip, the PDF, and a 320pt sidebar.

Popovers are fixed width (Read 400pt, Footnotes 300pt, Speed 300pt) with 16pt padding (14pt for the voice picker's 4 × 4 grid of 104pt tiles).

### Named Rules
**The One Centred Group Rule.** Voice, what to read and the start button stay together as one centred group; progress replaces the button in place rather than appearing elsewhere.

**The Settings Window Rule.** An option the user rarely changes (narration speed, file format, update checks) goes in Settings (⌘,), a grouped Form, never on the setup screen.

## Elevation & Depth

Depth comes from the system's own materials, not drawn shadows. Floating elements (the player bar, progress card, toasts) use Liquid Glass on macOS 26 (`glassEffect(.regular)`) and fall back on macOS 15 to `.regularMaterial` with a 10% hairline and a soft drop shadow. Controls use `.glass` and `.glassProminent` button styles, falling back to `.bordered` and `.borderedProminent`. Everything else on the window is flat, separated by quiet fills.

The one drawn light is the orb's: its base colour spills onto the window as a coloured glow, stronger while its sample plays.

### Shadow Vocabulary
- **Orb light spill** (base colour at 28%, blur radius 16% of the orb, y 6%; 55% and 30% while its sample plays): the orb lighting what it sits on.
- **Material fallback** (`black 12%, radius 12, y 4`): macOS 15 glass panels only.
- **Slider thumb** (`black 18%, radius 2.5, y 1`; 28%, radius 5, y 2 while dragging): the custom speed slider.

### Named Rules
**The Glass Through Glass.swift Rule.** Every glass surface goes through the helpers in `Glass.swift` (`glassPanel`, `glassCircle`, `glassButton`, `prominentGlassButton`) so macOS 15 gets a matching material. Never call `glassEffect` directly in a view.

## Shapes

Continuous rounded rectangles and capsules, sized by role: 8pt for the text editor, 10pt for the speed field, 12pt for the document card and toasts, 14pt for the drop zone, entry panels and picker tiles, 16pt for the progress card, 24pt for the player bar. Buttons, chips, hover backgrounds and the speed button are capsules; the orb, the play button and the picker's selection ring are circles. Borders appear only as state: the dashed drop stroke, the accent stroke when a file is dragged over the document card, the selected ring around a picker orb.

The orb's own edge is never an outline: a top-left catch of light (white 30% fading out) and a soft highlight (white 16% radial at 33%/24%) make it read as glass.

## Components

### Buttons
Native and few.
- **Shape:** capsule (system glass button shapes).
- **Primary:** Generate Audiobook, `prominentGlassButton`, large control size, waveform symbol, semibold body text, up to 320pt wide, ⌘↩. Disabled until something with pages is open. While generating it is replaced in place by the progress card with a Cancel button.
- **Secondary:** system bordered or glass buttons (Paste Link, Paste Text, Choose Pages…, Save as PDF…); text-only actions use `.link` style (Cancel, Select All, Settings…).
- **Hover / Press:** system behaviour for system styles. Custom plain buttons show a capsule of `Color.primary` at 6–7% on hover (speed button: 10% while its popover is open).

### Chips
- **Style:** glass button (`.glass`; `.bordered` on macOS 15), large control size, callout text: a secondary label, a medium-weight value truncated at 190pt, and a 9pt bold chevron. "Read: All 42 pages ⌄", "Footnotes: Skipped ⌄".
- **State:** each opens a popover with the full choice (chapters, page ranges, Choose Pages…, Save as PDF…; or a radio group for footnotes). Both chips always look alike.

### Cards / Containers
- **Document card:** 12pt corners, `Color.primary` 5% fill, 12 × 14pt padding, document symbol, name (headline, up to 2 lines), meta line ("21 of 42 pages · about 1 h 05 min", callout, secondary, monospaced digits), a tertiary close glyph.
- **Drop zone (empty state):** 14pt corners, 2.5% fill, dashed 1.5pt stroke; on drag-over the stroke and the 30pt light document symbol turn accent and the fill becomes accent at 8%.
- **Entry panels (link, text, busy):** 14pt corners, 4% fill, 16pt padding.
- **Progress card:** glass panel, 16pt corners, 12 × 16pt padding, max 440pt, callout secondary text with a small linear progress bar.

### Inputs / Fields
- **Style:** system rounded-border text fields, small control size in popovers. The text editor is a 140pt-tall `TextEditor` on the text background colour at 60% with an 8pt radius and a 12% hairline.
- **Speed field:** the 34pt rounded numeral becomes an editable field with an accent 8% fill and accent 70% 1.5pt stroke; an unreadable value shakes it sideways with a haptic tick.

### Navigation
Standard macOS: menu bar commands with shortcuts for every main action (⌘O, ⇧⌘P, ⌘N, ⇧⌘V, ⇧⌘S, ⇧⌘D, ⇧⌘E, ⇧⌘R, ⌘,), a toolbar with titled items in the reader (New Document back button; AirDrop, Share, Export menu), and a status pill in the setup toolbar only while the engine is not ready.

### Voice Orb (signature component)
A circle of domain-warped cloud lit from a roaming core inside it, drawn by a Metal `colorEffect` shader (`VoiceOrb.metal`) with a mesh-gradient fallback when no metallib is bundled. Each voice passes four colours (deep, base, light, cloud) and a temperament: spin (direction and speed), twist, number of spiral arms, grain, warp, pulse, glow, flicker, wander, haze, breathing rate and depth, and a phase so no two orbs move in step. Sizes: 168pt on the stage (128pt compact), 72pt in the picker, 26pt in the player.

It animates on a `TimelineView` at 60fps while Narrate is frontmost, 15fps while it's behind other apps, and pauses when the window is occluded or Reduce Motion is on (breathing is also zeroed under Reduce Motion). While its own sample plays, its energy and audio level speed the swirl, brighten the core, scale it to 1.06 (+ up to 0.06 with level) on a spring (0.45s, bounce 0.3), and strengthen its light spill.

The stage orb and voice name are one button that opens the voice picker popover (⇧⌘V): a 4 × 4 grid of orbs, hover to hear a sample, click to choose (a 2.5pt accent ring springs in, the popover closes after 220ms). The name's chevron turns accent and gains a 7% capsule on hover; the orb itself does not.

### Read-Along Text
An `NSTextView` with the document title above the text, New York 18.5pt body, read words fading to secondary label and the spoken word highlighted. It follows the narration with a 0.25–0.5s ease-out scroll that keeps the word about 38% down the view, stops following the moment the user scrolls, and resumes after 10 quiet seconds while playing. Clicking any word seeks there.

### Player Bar
A 96pt-tall glass panel (24pt corners, max 1000pt wide, 16pt from the window edges) floating over the text: the voice button (26pt orb, title, voice and format) on the left; transport in the middle (paragraph, −10s, a 44pt accent glass play circle, +10s, paragraph) over a 460pt scrubber with generated parts marked beneath; generation progress and the speed button on the right. The speed popover holds a custom 1–3× slider that snaps to each 0.5× with a haptic tick.

## Do's and Don'ts

### Do:
- **Do** use system semantic colours and SwiftUI text styles for everything except the voice orb, the voice name (24pt semibold) and the reading text (New York 18.5pt).
- **Do** keep exactly one prominent control per moment, in the system accent (Generate Audiobook on the setup screen, Open PDF… while nothing is open, the play circle in the reader, Done in Choose Pages).
- **Do** present choices as glass chips that open popovers, through the `Glass.swift` helpers so macOS 15 gets materials.
- **Do** put rarely changed options in the Settings window (⌘,) and give every main action a menu command and shortcut.
- **Do** let each orb keep its own rhythm, and brighten it only while its own sample is playing.
- **Do** honour Reduce Motion (orbs pause, springs drop to no animation) and throttle the orbs when Narrate is in the background.

### Don't:
- **Don't** make an orb follow the pointer or reflect app state such as progress or generation; its only change is brightening while its own sample plays. The earlier progress ring around the stage orb was removed for this reason.
- **Don't** add hint lines, accent or note lines, or section headers to the setup screen: less text is more there.
- **Don't** add a brand accent colour or a second strong colour; the orb's palette is the only one.
- **Don't** build custom chrome where a system control, glass style or SF Symbol exists.
- **Don't** set interface text in the serif, or reading text in SF.
- **Don't** call `glassEffect` directly in a view; go through `Glass.swift`.
