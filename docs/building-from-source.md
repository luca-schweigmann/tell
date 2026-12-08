# Building from Source

Official, signed builds are on [usetell.app](https://usetell.app). Building from source is for contributors and for
anyone who wants to verify what they run. Binaries you build yourself are unsigned (macOS will ask you to allow them
in **System Settings → Privacy & Security**).

All test suites are headless: they never press keys, click, paste into real apps, open windows or need the network.

## Repository map

| Folder | Platform | Toolchain |
|---|---|---|
| `TellCore/` | macOS + iOS shared core | Swift 6 (Xcode 16+) |
| `app/` | macOS app | Swift 6, macOS 14+, Apple Silicon |
| `ios/` | iPhone app + keyboard | Xcode 16+, iOS 18+, XcodeGen |
| `crossplatform/tell-core-rs/` | Linux + Windows core and `tell` CLI | Rust stable |
| `crossplatform/windows/` | Windows app | Rust stable, MSVC target |
| `crossplatform/linux/` | Linux packaging and scripts | Bash |
| `tell-relay-worker/`, `clip-worker/` | Self-hosted services | Node.js 22+ |

## macOS

```bash
# Shared core: unit, parity, privacy-isolation and sync tests
cd TellCore && swift test

# App: build and run the headless selftest (550+ checks)
app/scripts/selftest.sh

# Optional: an unsigned local Tell.app bundle in app/dist/
app/build-app.sh --no-install
```

The selftest skips the Neural Engine model checks by default; pass `--with-models` to include them.

## iOS

```bash
cp ios/Local.xcconfig.example ios/Local.xcconfig   # set your own DEVELOPMENT_TEAM
cd ios && xcodegen generate
open TellIOS.xcodeproj
```

Run the `TellIOS` scheme on a device or simulator. The keyboard extension needs **Allow Full Access** for the
microphone.

## Windows (Windows 10/11 x64)

```powershell
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml
cargo test --manifest-path crossplatform/windows/Cargo.toml

cd crossplatform/windows
$env:RUSTFLAGS = "-C target-feature=+crt-static"
cargo build --release --target x86_64-pc-windows-msvc --features sherpa
./packaging/fetch-model.ps1 -Destination C:\models
dotnet tool install -g vpk
./packaging/package.ps1 -Exe target\x86_64-pc-windows-msvc\release\tell.exe -ModelDir C:\models\parakeet-tdt-0.6b-v3-int8
```

`dist\` then holds `Tell-win-x64-Setup.exe`, `Tell-win-x64-portable.zip`, `SHA256SUMS.txt` and the Velopack feed.
The unit and flow tests also run on Linux and macOS, so you can work on most of the Windows app without Windows.

## Linux (x86_64, glibc ≥ 2.39)

```bash
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml
cd crossplatform/tell-core-rs
cargo build --release --features sherpa
./target/release/tell setup     # downloads the speech model once (~640 MB), picks a hotkey
./target/release/tell doctor    # tells you what is still missing
```

Runtime packages: `wl-clipboard`, `wtype` (or `ydotool` on GNOME/KDE), `pipewire`; for the pill `gtk4-layer-shell` and
`python-gobject`. See [`crossplatform/linux/README.md`](../crossplatform/linux/README.md).

## Workers

```bash
cd tell-relay-worker && npm ci && npm test     # Vitest + Cloudflare Workers pool
cd clip-worker && npm test                     # Node test runner, no install needed
```

## Before you open a pull request

```bash
scripts/oss-leak-check.sh    # no private paths, internal names or secrets
```

CI runs the leak and secret scan, the Rust core tests, the Swift core tests and both worker suites on every pull
request (`.github/workflows/ci.yml`).
