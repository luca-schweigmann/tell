# Privacy and Security

Tell listens to your microphone and, during meetings, to your system audio. The design goal is simple: **nothing
leaves your device unless you explicitly ask for it.**

## Guarantees

| Guarantee | How it is enforced |
|---|---|
| Speech recognition is 100 % local | Parakeet / Apple `SpeechAnalyzer` run on device. There is no cloud speech-to-text code path. |
| No account, no telemetry, no analytics | No SDKs, no crash reporters, no usage pings. |
| `Local` stays local | Meetings, clips and recordings with a `Local` privacy profile are excluded from sync, clip sharing and MCP. Verified by `PrivacyIsolationTests` against real databases over every transport. |
| Excluded apps stay private | Dictations into excluded apps, password fields and incognito mode never reach history, MCP or sync. |
| Network code is inventoried | In `TellCore`, only the sync transports and the clip uploader may use networking APIs. A source scan test fails if anything else does. |
| Agents only see what you share | `tell-mcp` exposes only meetings you shared one by one; revocation is immediate. Dictation history for agents is opt-in. |
| No dictation is lost | Audio is written to disk while recording and text is saved before insertion. |

## Network surface

Everything Tell can talk to over the network, and when.

| Connection | Default | Trigger | What is sent |
|---|---|---|---|
| Speech model download (Hugging Face) | On first run, if no model is bundled | Setup | Nothing personal: a model file request |
| Update check: Sparkle (macOS), Velopack (Windows), `tell update` (Linux) | macOS / Windows: on; Linux: only on demand; portable Windows: only from the menu | Timer or menu | Version and platform |
| Tell Relay sync (`sync.usetell.app` or your own relay) | Off | You enable Device Sync | End-to-end encrypted TSB1 blobs only |
| Bring-your-own storage (S3 / R2 / WebDAV / folder) | Off | You configure it | End-to-end encrypted TSB1 blobs only |
| Bonjour LAN sync (`_tell-sync._tcp`) | Off | You enable Wi-Fi sync | HMAC-authenticated, AES-256-GCM frames |
| Clip share link (`clip-worker`) | Off | You click **Create link** on a clip | That clip's export, title, chapters and transcript |
| Feedback (`feedback.usetell.app`) | Off | You send the feedback form | Exactly the text and diagnostics shown in the form |

Nothing else. Meetings and recordings with a `Local` profile cannot use any row of this table.

## `Local` isolation

Privacy profiles are a type, not a convention:

- `Local` profiles have an empty host allowlist; any enricher with a network endpoint is refused.
- Local meetings live in a physically separate, sealed database (`tell-protected.db`, `0600`, excluded from backups)
  that the sync engine cannot open, even if renamed.
- A profile can only become stricter during and after a recording. Switching a shared meeting to `Local` revokes the
  share and removes the copy from the syncable database.
- Clips carry an HMAC profile seal and a lock marker. A manifest rewritten to "private" does not unlock upload, MCP or
  the coding-agent handoff.
- The self-hosted `clip-worker` refuses to store or serve anything tagged with a local-only privacy value (`403`),
  as a second line of defense.

## Encryption at rest

Meeting journals are written atomically as AES-256-GCM files (`.sealed`, file ID as AAD, `0600`, folder `0700`). The key
lives in the macOS Keychain (this device only). Without the key, nothing is written; Tell never falls back to plain
text.

## Windows hardening

- **Zero admin.** Installs per user under `%LocalAppData%\Tell`; never writes to `HKLM` or `Program Files`.
- **Loopback RPC.** The local UI binds to `127.0.0.1` on an ephemeral port, checks `Host`, `Origin` and
  `Sec-Fetch-Site` exactly and requires a 256-bit per-session token.
- **DLL search order.** `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32)` and a statically linked CRT.
- **Fixed update source.** Release builds reject custom update feeds; only debug and test builds accept one.
- **Elevated windows.** Tell checks the target window's integrity level and never types into elevated windows
  blindly; the text goes to history and the clipboard instead.

## Code signing

- **macOS:** Developer ID signed, notarized, Sparkle updates signed with EdDSA.
- **iOS:** App Store distribution.
- **Windows:** Free code signing provided by [SignPath.io](https://signpath.io), certificate by
  [SignPath Foundation](https://signpath.org). Releases are built only on GitHub-hosted runners from this repository
  (`.github/workflows/windows-release.yml`).
- **Linux:** `tell update` verifies the release before switching and keeps the previous version for rollback.

See [SECURITY.md](../SECURITY.md) for the full code signing policy and how to report a vulnerability.
