<p align="center">
  <a href="https://usetell.app"><img src="docs/assets/tell-hero.png" alt="Tell: hold a key, speak, release. Your text appears where your cursor is." width="100%"></a>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-F4EFE6?labelColor=0B0C10" alt="MIT License"></a>
  <a href="https://github.com/luca-schweigmann/tell/actions/workflows/ci.yml"><img src="https://github.com/luca-schweigmann/tell/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/luca-schweigmann/tell/releases/latest"><img src="https://img.shields.io/github/v/release/luca-schweigmann/tell?color=FF5232&labelColor=0B0C10" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/platforms-macOS%20%C2%B7%20iOS%20%C2%B7%20Windows%20%C2%B7%20Linux-A9A7B0?labelColor=0B0C10" alt="Platforms: macOS, iOS, Windows, Linux">
</p>

<p align="center">
  <a href="https://usetell.app"><b>Download</b></a> ·
  <a href="https://usetell.app/docs/">Docs</a> ·
  <a href="docs/architecture.md">Architecture</a> ·
  <a href="docs/privacy-and-security.md">Privacy</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

# Tell

**Hold a key, speak, release. Your text appears where your cursor is.**

Tell is free voice dictation, meeting notes and screen clips for **macOS, iPhone, Windows and Linux**. Speech
recognition runs entirely on your device with open-weight models. No account, no cloud dictation, no subscription.

- **Dictate anywhere.** A global hold-to-talk key on desktop, a full keyboard with a dictation bar on iPhone.
- **Never lose a word.** Audio is written to disk while you speak, from one-second replies to twenty-minute notes.
  If anything blocks insertion, the text waits in history.
- **Learns your vocabulary.** A personal dictionary with *heard as* aliases and voice snippets, shared across devices.
- **Meetings.** Records *you* (microphone) and *them* (system audio) on separate tracks. Your notes stay yours;
  Tell adds only what the transcript can prove.
- **Clips.** Capture a screen or window with a spoken note, ready as video, image and Markdown.
- **Agent-ready.** A local `tell` CLI with a `--json` contract and a local MCP server for Claude Code, Codex, Cursor
  and T3 Code.

## Privacy, by construction

| | |
|---|---|
| Speech-to-text | 100 % on device (Parakeet TDT 0.6B v3, Apple `SpeechAnalyzer` on iPhone) |
| Account, telemetry, analytics | None |
| `Local` meetings and excluded apps | Never synced, shared or exposed to agents. Enforced by tests |
| Sync | Optional, end-to-end encrypted (AES-256-GCM, 12-word BIP39 key). The relay only stores opaque blobs |
| Network | Opt-in only. Every connection is listed in [docs/privacy-and-security.md](docs/privacy-and-security.md) |
| Self-hosting | Run your own sync relay and clip viewer on Cloudflare: [docs/sync-and-self-hosting.md](docs/sync-and-self-hosting.md) |

## How it works

| Layer | Apple platforms | Windows and Linux |
|---|---|---|
| Core | `TellCore/` (Swift 6 package) | `crossplatform/tell-core-rs/` (Rust) |
| App | `app/` (SwiftUI + AppKit), `ios/` (app + keyboard) | `crossplatform/windows/` (tray + WebView2 pill), `crossplatform/linux/` (service + layer-shell pill) |
| Speech | Parakeet on the Neural Engine (Core ML) | Parakeet on the CPU (sherpa-onnx) |
| Shared contract | `contract/`: TSB1 sync, relay API, schemas, and a 375-case post-processing parity fixture both cores must match | |

One process from microphone to inserted text. No Electron, no Python daemon, no background IPC server.
Read more in [docs/architecture.md](docs/architecture.md).

## Quickstart

**Install** the signed builds from **[usetell.app](https://usetell.app)**: macOS 14+ (Apple Silicon), iOS 18+,
Windows 10/11 x64 (no admin rights needed) and Linux x86_64.

**Build from source:**

```bash
# macOS: shared core and app selftest
cd TellCore && swift test && cd ..
app/scripts/selftest.sh

# Windows and Linux: Rust core and Windows app
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml
cargo test --manifest-path crossplatform/windows/Cargo.toml
```

iOS, packaging and platform details: [docs/building-from-source.md](docs/building-from-source.md).

## Documentation

| Guide | |
|---|---|
| [Architecture](docs/architecture.md) | Dictation path, modules, data locations, test philosophy |
| [Privacy and Security](docs/privacy-and-security.md) | Guarantees, full network surface, `Local` isolation, Windows hardening, signing |
| [Sync and Self-Hosting](docs/sync-and-self-hosting.md) | TSB1, 12-word keys, QR pairing, your own relay and clip viewer |
| [CLI and MCP](docs/cli-and-mcp.md) | `tell --json` contract, MCP setup for Claude Code, Codex, Cursor and T3 Code |
| [Building from Source](docs/building-from-source.md) | macOS, iOS, Windows, Linux, Workers |
| [Design System](DESIGN.md) | Colors, the dictation pill, motion, accessibility |
| [User docs](https://usetell.app/docs/) | Setup, FAQ, troubleshooting |

## Contributing

Bug reports, recognition-accuracy reports and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md)
and [AGENTS.md](AGENTS.md); please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Security issues go through
[SECURITY.md](SECURITY.md), never public issues.

## Credits

Tell stands on excellent open work:

- [NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3): the speech model (CC BY 4.0).
- [FluidAudio](https://github.com/FluidInference/FluidAudio): Parakeet on the Apple Neural Engine.
- [Hex](https://github.com/anomalyco/hex): the foundation of the iOS app.
- [Sparkle](https://sparkle-project.org): signed macOS updates.
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) and [Velopack](https://velopack.io): speech and updates on
  Windows and Linux.

Full list and licenses: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** [@luca-schweigmann](https://github.com/luca-schweigmann)
- **Approvers:** [@luca-schweigmann](https://github.com/luca-schweigmann)

Windows release binaries are built exclusively on GitHub-hosted runners from this repository
([`windows-release.yml`](.github/workflows/windows-release.yml)).

**Privacy policy:** This program will not transfer any information to other networked systems unless specifically
requested by the user or the person installing or operating it. Details: [SECURITY.md](SECURITY.md#code-signing-policy)
and [usetell.app/datenschutz](https://usetell.app/datenschutz/).

## License

Source code: [MIT](LICENSE). The **Tell** name, icons and official signed binaries are covered by
[TRADEMARKS.md](TRADEMARKS.md).
