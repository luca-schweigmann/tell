# Architecture

Tell is two native code bases that share one set of contracts: **Swift 6** for macOS and iOS, **Rust** for Windows
and Linux. There is no Electron, no Python daemon, no LaunchAgent and no background IPC server in the runtime path.
Audio goes from the microphone to inserted text inside one process.

```
                 ┌────────────────────── contract/ ──────────────────────┐
                 │ TSB1 sync envelope · BIP39 words · diff3 · relay API   │
                 │ SQLite schemas · post-processing parity fixtures       │
                 └───────────────┬───────────────────────┬────────────────┘
                                 │                       │
        Swift 6 (Apple)          │                       │          Rust (Windows, Linux)
 ┌───────────────────────────────┴───┐           ┌───────┴──────────────────────────────┐
 │ TellCore/  (SwiftPM, macOS + iOS) │           │ crossplatform/tell-core-rs/          │
 │  TellCore · TellMeetings ·        │  parity   │  post-processing · glossary ·        │
 │  TellSync · TellClips · TellMCP   │◀─────────▶│  SafeRecorder · ASR · CLI · MCP      │
 ├───────────────────┬───────────────┤  375 cases├──────────────────┬───────────────────┤
 │ app/  macOS app   │ ios/ app +    │           │ crossplatform/   │ crossplatform/    │
 │ (SwiftUI+AppKit)  │ keyboard ext. │           │ windows/ (tray,  │ linux/ (service,  │
 │                   │               │           │ WebView2 pill)   │ layer-shell pill) │
 └───────────────────┴───────────────┘           └──────────────────┴───────────────────┘
                                 │                       │
                 ┌───────────────┴───────────────────────┴────────────────┐
                 │ optional, self-hostable: tell-relay-worker/ · clip-worker/ │
                 └────────────────────────────────────────────────────────────┘
```

## The dictation path

1. **Trigger.** A global hotkey or mouse button (macOS event tap, Windows `WH_KEYBOARD_LL`, Hyprland `bind`/`bindr`
   or X11 `XGrabKey` on Linux). Hold to talk, or toggle.
2. **Capture.** 16 kHz mono PCM. Every block is written to disk immediately (`RecordingSpool` on Apple,
   `SafeRecorder` in Rust) with a WAV header that is valid after every block. A crash mid-sentence leaves a playable file.
3. **Recognition.** NVIDIA Parakeet TDT 0.6B v3, fully on device:
   - macOS: Core ML on the Neural Engine via [FluidAudio](https://github.com/FluidInference/FluidAudio).
   - iOS: Apple `SpeechAnalyzer` on device by default; Parakeet via Core ML as an opt-in on devices with ≥ 8 GB RAM.
   - Windows and Linux: [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) on the CPU (ONNX Runtime).
   Long dictations are recognized in chunks while you speak, so only the last chunk is left after you release the key.
4. **Post-processing** (`LocalPostprocess` in Swift, `postprocess` in Rust): aliases → filler words → decoder loop
   collapse → context disambiguation → glossary snapping (phonetic and spelling) → snippets. Sub-millisecond, no model,
   deterministic. Both implementations are checked against the same frozen fixture
   (`TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json`, 375 cases, zero deviations allowed).
5. **Persist, then insert.** The final text is saved before anything is pasted. Insertion uses the pasteboard with ⌘V (or direct
   accessibility insertion) on macOS, `SendInput` Unicode on Windows (clipboard with restore guard for long text) and `wtype`/`xdotool` on
   Linux. If insertion is impossible (password field, focus changed, elevated window), the text stays in history and
   the pill offers **Insert**.

## Invariant: no dictation is lost

From a one-second reply to a twenty-minute note, every failure path ends with recoverable audio and text: model still
loading, recognition stalled, timeout, crash, paste blocked. Stalled recognitions are quarantined and retried last;
`tell recover` (Windows and Linux) and the **Recover recordings** menu (macOS) bring them back.

## Swift packages (`TellCore/`)

| Module | Responsibility |
|---|---|
| `TellCore` | Post-processing, content guard, speech gate, stream cutting, WAV writer, recording spool, glossary store, privacy profiles, journal cipher |
| `TellMeetings` | Dual-track meetings (microphone + system audio), consent, RAM-only buffer, echo marking, note anchoring, number guard, hybrid notes, encrypted journal, agent sharing |
| `TellSync` | Zero-knowledge sync: BIP39 key, TSB1 envelope, replica with last-writer-wins and paragraph diff3, relay / S3 / WebDAV / folder / Bonjour transports |
| `TellClips` | Screen clips with spoken notes, sealed manifests, streamed share-link upload |
| `TellMCP` | stdio MCP server (`tell-mcp`) and one-click client setup |

Network APIs are allowed only in the sync transports and the clip uploader. A source-inventory test fails the suite
if any other file in the package uses a networking API.

## Rust crates (`crossplatform/`)

| Crate / folder | Responsibility |
|---|---|
| `tell-core-rs` | Library `tell_core` and binary `tell`: post-processing port, glossary and snippets in the exact macOS file format, `SafeRecorder`, ASR trait + sherpa-onnx engine, platform traits, agent CLI, `tell mcp` |
| `windows` | `tell.exe`: tray app, WebView2 pill, WASAPI capture (incl. loopback for meetings), TellSync client, Velopack updates, MSIX packaging |
| `linux` | Install script, systemd user service, layer-shell pill, AppImage packaging, headless E2E scripts |

## Data locations

| Platform | Location |
|---|---|
| macOS | Tell's folder under `~/Library/Application Support/` (internal SSD only, never an external volume) |
| iOS | App Group container `group.app.usetell.tell` |
| Windows | `%LocalAppData%\TellData` (installed) or `TellData\` next to `tell.exe` (portable) |
| Linux | `$XDG_DATA_HOME/tell` (`~/.local/share/tell`), overridable with `TELL_HOME` |

## Testing philosophy

Tests are headless. They never send synthetic keystrokes, clicks or pastes to real apps, never open windows and never
need the network. Real microphone, hotkey and paste behaviour is verified by hand before release. See
[building-from-source.md](building-from-source.md) for the commands.
