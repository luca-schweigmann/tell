# Tell Design System

The visual and interaction rules for Tell on macOS, iOS, Windows and Linux. Tokens live in code
(`DesignTokens.swift` in the macOS app sources, `crossplatform/windows/ui/index.html`) and are enforced by the design lint
(`app/design-lint.rules.json`) inside the macOS selftest. This document explains the intent behind them.

## 1. Principle: quiet precision

A dictation app is good when it is invisible 99 % of the time, reassures you in the corner of your eye while you
speak, and keeps everything else in one calm, native window.

- **Every element earns its place.** No eyebrows, decorative dividers, status dots or jargon on primary surfaces.
- **Effortless by default.** Learning, context and microphone warm-up happen automatically. Settings exist to override,
  not to set up.
- **Native first.** System materials, adaptive light and dark appearance, real platform menus, platform shortcuts
  (⌘ on Apple, Ctrl on Windows and Linux).

## 2. Color

| Role | Value | Used for |
|---|---|---|
| **Obsidian** | `#0B0C10` (glass top `#1B1D24`) | The dictation pill, dark surfaces, primary button ink in light mode |
| **Paper** | `#F4EFE6` (icon ivory `#F6F2EA`) | Text on Obsidian, the apple mark at rest, website and docs foreground |
| **Signal Vermilion** | `#FF5232`, highlight `#FF7448` | Active listening only: the apple while recording, waveform peaks, the menu bar icon while speaking |
| **Icon lacquer** | `#FF5E3A` → `#EA3B1C` → `#A81B0D` | The app icon and app tile background, never UI chrome |
| **Rewrite Indigo** | `#8474FF` | Active rewrite mode (text selected) and the agent target chip at 20 % |
| **Platinum** | `#FFFFFF` → `#D4D8E1` | Waveform bars and the dark-mode primary button |
| **Success / Warning** | System green / system orange | Window status only. Never in the pill; the pill confirms with the arrow hit |

Window surfaces follow the platform: `DS.canvas` (light `#F3F3F5`, dark `#1D1D1F`), cards with a 1 px hairline
(`primary @ 8 %`) and a soft specular edge in dark mode.

**Rule:** Vermilion means "Tell is hearing you". If it is on screen and the microphone is closed, it is a bug.

## 3. Brand

- **Name:** Tell. Wordmark `tell` followed by a vermilion period.
- **Mark:** a whole, symmetric apple pierced by an arrow at 45°. One geometry (`TellMark`) is reused for the app icon,
  the app tile, the menu bar template icon and the pill state mark.
- **App icon:** obsidian apple with an ivory arrow on full-bleed vermilion lacquer. The operating system applies the
  mask. The master PNG lives in `app/Resources/`; `app/scripts/build-icon.sh` and `ios/scripts/make-ios-icon.swift`
  derive every size from it. Never redraw the icon in CSS, SVG or SwiftUI shapes.
- **Menu bar / tray icon:** 18 × 18 pt template at rest; while recording the apple turns Signal Vermilion.

## 4. Typography

- **Apple platforms:** SF Pro through the system font. **Windows:** Segoe UI Variable. **Linux:** the desktop's UI font.
  **Web and docs:** Geist.
- Numbers that change (timer, latency, counts) always use tabular figures (`.monospacedDigit()`, `tabular-nums`).
- **Window hierarchy:** page title 20 pt semibold (tracking −0.2), section label 12 pt semibold secondary, row 13 pt,
  row subtitle 11.5 pt secondary, dictation text at body size with generous line height and direct selection.
- **Pill:** status and timer 12 pt medium; the timer animates with a numeric content transition.

## 5. The dictation pill (HUD)

The pill is the product. It is a floating Obsidian capsule that never takes focus.

- **Shape:** capsule, 32–38 pt high, 14 pt horizontal padding, 10 pt content spacing. Obsidian glass at 90 % over the
  platform HUD material, a top-lit specular rim (`white 24 % → 7 %`, 0.75 pt), a 0.5 pt outer hairline and a soft
  two-layer shadow so the edge stays crisp on pure white and on pure black.
- **Position:** top center by default, 14 pt below the menu bar on the active display. Six magnetic anchors (top and
  bottom × left, center, right). Drag with flick projection, then glide into the nearest anchor. Anchor and display are
  remembered.
- **States** (the apple is the state):
  - *Idle:* hidden.
  - *Listening:* the apple rests in muted platinum until the first real audio block arrives, then the arrow fires once
    and the apple turns vermilion and breathes with the voice level. Waveform bars on the right.
  - *Silent microphone:* after 2 s without frames, or 1.2 s of digital silence, the waveform is replaced by a one-line
    warning. Recording continues; nothing is discarded.
  - *Transcribing:* only shown after 250 ms, so fast dictations jump straight to the hit.
  - *Inserted:* the arrow flies into the apple, then the pill fades out. Optional one-line result
    (`Inserted · 118 ms`).
  - *Saved instead of inserted:* when a password field, an app switch or a blocked paste prevents insertion, the pill
    says so and offers **Insert**. The text is already in history.
  - *Learned / snippet / undo:* one line plus one capsule button, 5 s, paused on hover.
- **Waveform level is perceptual:** `rms → dBFS → (dB + 46) / 36 → ^0.82`, fast attack, slow release, at most 30 fps.
- **No sound.** Start and stop are silent. The pill is the only feedback.

## 6. Motion

| Token | Value | Use |
|---|---|---|
| `pillIn` | spring, response 0.24, damping 0.86 | Pill appears from its anchor edge (offset 8 pt, scale 0.95, blur 2.5 → neutral) |
| `pillOut` | ease-out, 0.16 s | Pill leaves |
| `pillMorph` | spring, response 0.24, damping 0.90 | State changes; width morphs, content cross-fades |
| `snappy` | spring, response 0.22, damping 0.92 | Clicks in settings |
| `gentle` | spring, response 0.25, damping 0.95 | Window transitions |

- UI state changes finish under 300 ms and never scale from zero. Breathing, spinners and the arrow hit are the only
  decorative motion.
- Every animation is interruptible and continues from the current state.
- **Reduce Motion:** a 0.12 s cross-fade only. No offset, scale or blur; anchors snap immediately.

## 7. Surfaces per platform

**macOS.** A real `NSMenu` in the menu bar (never a popover). A main window (820 × 600 pt) with exactly three sidebar
entries: History, Meetings, Words. `⌘K` searches everything, `⌘,` opens a separate Apple-style settings window with
four tabs. History is a dense, borderless list grouped by day with the target app's real icon. One primary button per
view.

**iOS.** A full keyboard extension with a VoiceBar (dictate without switching apps) and the same apple state mark,
plus a companion app with an inbox of dictations, meetings, words and search. Native navigation and swipe actions.

**Windows.** A tray icon with a state dot (ready, recording, recognizing) and a native menu, the same Obsidian pill
rendered in WebView2 (click-through, never focused), and a settings window that mirrors the macOS tabs. Per-user,
no admin rights.

**Linux.** A layer-shell pill on Wayland compositors that support it, the system tray where available, and the `tell`
CLI for everything else. Behaviour, not chrome, is kept identical across platforms.

## 8. Writing in the interface

- Short, concrete, sentence case. One line per hint.
- Status is text or position, never a colored dot.
- No generic AI iconography (sparkles, gradient tiles). The apple is the brand.
- Errors say what happened and what is safe: "Saved. Press Insert to paste it."

## 9. Accessibility

- Every interactive row uses a full-width hit area (min. 36 pt high) and a content shape, not just the label.
- Every icon-only control has an accessibility label; menus are announced ("More actions").
- Color is never the only signal: recording is also the animated mark and the timer; warnings carry text and a symbol.
- Contrast meets WCAG AA on both Obsidian and light surfaces. Text in the pill is Paper on Obsidian (> 15:1).
- Reduce Motion is honoured everywhere (see Motion). Light and dark appearance are rendered offscreen for review with
  `--render-variants` and `--render-onboarding`.

## 10. Removed on purpose

| Removed | Why |
|---|---|
| Menu bar popover | Jumped, closed unreliably, too small for history and settings |
| Mode badges and colored dots on the pill | Noise while speaking |
| Colored status dots in windows | Status is text or position |
| Sparkle tiles for learned words | Generic decoration without information |
| Latency on the pill | Not useful while dictating; it stays in history |
| Start and stop sounds | The pill is enough |
| One endless settings scroll | Four tabs, about one viewport each |
