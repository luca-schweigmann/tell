# Security Policy

Tell handles microphone audio, dictations, and meeting transcripts. Security and local-first privacy are core invariants, not add-ons.

## Privacy & Security Architecture

- **100% on-device speech recognition:** Audio is recorded and transcribed locally. No cloud STT, no account, no telemetry.
- **Zero-knowledge sync (TSB1):** Optional cross-device sync (`TellSync` / `tell-relay-worker`) encrypts every bundle end-to-end with AES-256-GCM derived via HKDF from a 12-word BIP39 key (`contract/tsb1.md`). The relay only stores opaque padded blobs.
- **Strict `Local` isolation:** Meetings marked `Local` and dictations in excluded apps are enforced in code and tests to never leave the device via sync, clips, or MCP.
- **Loopback RPC hardening (Windows):** Local UI/RPC binds to `127.0.0.1` on an ephemeral port, enforces exact `Host`/`Origin`/`Sec-Fetch-Site`, and requires a 256-bit per-session token.
- **Zero-Admin Windows runtime:** Installs per-user under `%LocalAppData%\Tell` with `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32)` and static CRT.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately via **GitHub Security Advisories** (*Security → Advisories → Report a vulnerability*) or via the private security contact listed on [usetell.app](https://usetell.app).

Please include:
- Affected platform and version (macOS, iOS, Windows, Linux, or worker)
- Steps to reproduce or proof of concept
- Expected vs. actual security boundary

We aim to acknowledge reports within 48 hours and coordinate a fix before public disclosure.

## Code signing policy

macOS releases are signed with Apple Developer ID and notarized by Apple. Windows preview releases are currently unsigned and published with verified `SHA256SUMS.txt` checksums until commercial Windows code signing is enabled.

- **Committers and reviewers:** Luca Schweigmann (`@luca-schweigmann`)
- **Approvers:** Luca Schweigmann (`@luca-schweigmann`)
- **Build integrity:** Official Windows releases are built exclusively on GitHub-hosted `windows-2025` runners from this repository via `.github/workflows/windows-release.yml`.
- **Privacy policy:** This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it. Tell performs 100% local on-device speech recognition with zero telemetry and zero analytics. Optional end-to-end encrypted sync (`TellSync`), optional update checks, and manual user-authored feedback submissions are strictly opt-in. See [usetell.app/datenschutz](https://usetell.app/datenschutz/).

