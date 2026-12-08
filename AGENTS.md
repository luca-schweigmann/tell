# Tell — Contributor and Agent Guide

Tell is a free, 100 % local voice dictation, meeting and clips app for macOS, iOS, Windows and Linux (MIT).
This file is the entry point for humans and coding agents. `CLAUDE.md` imports it.

## Invariants (never break these)

1. **No dictation is lost (1 s to 20 min).** Audio streams to disk while recording; recognized text is saved before
   insertion. Every failure path (model loading, stalled recognition, timeout, crash, paste blocked) ends with
   recoverable audio and text, never with only an error message.
2. **Local privacy.** Speech recognition runs on device. `Local` meetings, excluded apps, password fields and incognito
   dictations never leave the device via sync, clips or MCP. Never weaken `PrivacyIsolationTests`, `ClipSharePolicy`
   or the network inventory tests.
3. **Native runtime.** Swift 6 on Apple platforms, Rust on Windows and Linux. No Python daemon, no Electron, no
   background IPC server in the runtime path.
4. **Post-processing parity.** Swift and Rust must match the frozen fixture
   `TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json` exactly. Changing behaviour means updating both
   implementations and the fixture together, with a reason.
5. **Headless tests.** No synthetic keystrokes, clicks or pastes into real apps, no windows, no network.

## Layout

| Path | What |
|---|---|
| `TellCore/` | Swift package for macOS + iOS: `TellCore`, `TellMeetings`, `TellSync`, `TellClips`, `TellMCP` |
| `app/` | macOS app (SwiftUI + AppKit, macOS 14+, Apple Silicon) |
| `ios/` | iPhone app and keyboard extension (iOS 18+, XcodeGen) |
| `crossplatform/tell-core-rs/` | Rust core and `tell` CLI for Linux and Windows |
| `crossplatform/windows/` | Windows 10/11 app (tray, WebView2 pill, WASAPI, Velopack/MSIX) |
| `crossplatform/linux/` | Linux service, pill, installer, AppImage |
| `contract/` | Sync spec (TSB1), relay API, schemas, test vectors |
| `tell-relay-worker/`, `clip-worker/` | Self-hostable Cloudflare Workers |
| `docs/` | Architecture, privacy, sync, CLI/MCP, building from source |

## Build and test

```bash
cd TellCore && swift test                                          # Swift core
app/scripts/selftest.sh                                            # macOS app build + headless selftest
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml   # Rust core
cargo test --manifest-path crossplatform/windows/Cargo.toml        # Windows app
(cd tell-relay-worker && npm ci && npm test) && (cd clip-worker && npm test)
scripts/oss-leak-check.sh                                          # no private paths or internal names
```

Run the suites that cover your change and paste the result lines into the pull request.

## Pull requests

- Small, focused, with tests. One concern per PR.
- No personal paths, signing team IDs, secrets, audio recordings or model binaries.
- UI changes follow `DESIGN.md` and include before/after screenshots.
- Security issues go through `SECURITY.md`, not public issues.
- Branding rules for forks: `TRADEMARKS.md`.
