# Contributing to Tell

Contributions, bug reports, and platform improvements are welcome.

## Core Invariants

Before changing code, keep Tell's non-negotiable guarantees in mind:

1. **No dictation is ever lost:** Audio is persisted to disk while recording; recognized text is persisted before insertion; every failure path leaves recoverable audio/text.
2. **Local-first privacy:** Never add telemetry, analytics, or silent network calls. Anything marked `Local` or excluded must stay off the network and out of MCP/sync (enforced by automated tests).
3. **Headless tests only:** Automated tests must never synthesize global keystrokes, clicks, or pastes into real apps, and must never mutate real user data directories.
4. **Native, lightweight runtimes:** No Electron, no background Python daemon.

## Running Tests

### Swift Core (`TellCore` — macOS & iOS)

```bash
cd TellCore
swift test
```

### macOS App

```bash
app/scripts/selftest.sh    # build + headless selftest
```

### Rust Core & Linux / Windows Crates

```bash
# Shared Rust core (Linux + Windows)
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml

# Windows desktop shell, RPC, meetings, sync, clips
cargo test --manifest-path crossplatform/windows/Cargo.toml
```

### Cloudflare Workers (Optional Self-Hosting)

```bash
cd tell-relay-worker && npm ci && npm test
cd clip-worker && npm test
```

### Leak check

```bash
scripts/oss-leak-check.sh    # private paths, internal names and signing identities must stay out
```

## Pull Request Checklist

- Keep changes minimal, focused, and backed by tests.
- Run the relevant test suite(s) above and report exact results in your PR.
- Do not include personal paths, signing team IDs, API keys, or real audio recordings.
- Follow the [Code of Conduct](CODE_OF_CONDUCT.md).
- See [TRADEMARKS.md](TRADEMARKS.md) if you plan to ship your own fork binaries.
