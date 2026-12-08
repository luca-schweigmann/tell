## What and why

<!-- One or two sentences. Link the issue: Fixes #123 -->

## Platforms touched

- [ ] macOS (`app/`)
- [ ] iOS (`ios/`)
- [ ] Shared Swift core (`TellCore/`)
- [ ] Windows / Linux (`crossplatform/`)
- [ ] Workers / contract

## Verification

<!-- Paste the result lines of the suites you ran. -->

```
cd TellCore && swift test
app/scripts/selftest.sh
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml
scripts/oss-leak-check.sh
```

## Checklist

- [ ] No dictation can be lost on any new failure path (audio and text stay recoverable)
- [ ] No new network calls, telemetry or analytics; `Local` / excluded content stays on device
- [ ] Post-processing changes keep Swift and Rust in parity (fixture updated in both)
- [ ] Tests are headless (no synthetic keys, clicks, pastes or windows)
- [ ] UI changes follow `DESIGN.md` and include before/after screenshots
- [ ] No personal paths, secrets, recordings or model binaries
