# Tell for Windows 10/11 (x64)

`tell.exe` is Tell for Windows, built on the shared Rust core in [`../tell-core-rs`](../tell-core-rs/). Hold a key,
speak, release: the text appears in the active window. It needs no administrator rights, neither to install nor to
run, and never writes to `HKLM` or `Program Files`.

## Two editions

| File | For | Writes to |
|---|---|---|
| `Tell-win-x64-Setup.exe` | Your own PC | App in `%LocalAppData%\Tell`, data in `%LocalAppData%\TellData`, uninstall entry in `HKCU` |
| `Tell-win-x64-portable.zip` | Locked-down PCs | Only the extracted folder (`TellData\`) |

Portable mode is active when a `portable.flag` (or Velopack's `.portable`) sits next to the package root. It never
touches `TELL_HOME` or `%LocalAppData%`.

The installed edition keeps app and data apart because Velopack deletes `%LocalAppData%\Tell` on uninstall. Data from
older versions is migrated once on first start; nothing is overwritten, and if a file cannot be moved Tell refuses to
start and names it, rather than leaving it where an uninstall would delete it. One tray app runs per user and data
folder.

The data folder holds `config.json`, `data\recordings\` (history: `.done.wav`, `.txt`, `.raw.txt` per dictation),
`data\glossary.json`, `data\snippets.json`, `models\` and `logs\tell.log` (never dictated text).

## What happens when you dictate

1. **Key** (`trigger.primary`, default right Alt / AltGr): a low-level keyboard hook reports press and release. The
   synthetic left Ctrl that AltGr sends on many layouts is ignored, and a mask key stops Alt or Win from opening menus
   on release. Typing an AltGr character (AltGr+Q for `@`) never starts a dictation: another key within the first two
   seconds discards the recording.
2. **Recording** via WASAPI shared mode at 16 kHz mono. Every block goes to `<id>.wav.part` immediately. With
   `pre-roll` (default 300 ms) the microphone stays open for 60 s after a dictation and keeps a short ring buffer so
   the first syllable is never cut. Bluetooth microphones are never chosen automatically or held open.
3. **Recognition** with Parakeet TDT 0.6B v3 through sherpa-onnx (threads = physical cores, max. 8). Long dictations
   are recognized in chunks while you speak. A recognition that hangs longer than 2 min + 2 × the recording length is
   abandoned, the model reloads and the recording stays recoverable. Post-processing follows, then the text is saved
   as `<id>.txt` **before** anything is inserted.
4. **Insertion:** short text is typed with `SendInput` Unicode (umlauts, €, emoji, independent of keyboard layout) in
   50-character chunks, checking before each chunk that the target window is still in front. From 400 characters on,
   Tell pastes through the clipboard and restores what was there, unless you copied something new in the meantime or
   the clipboard holds rich content (then it types).

The text is **not** inserted, but put on the clipboard and in history with a notice, when the target window runs
elevated (Windows would silently drop the input), the window changed after key-up, or no input target exists (lock
screen, UAC prompt).

If recognition fails, the recording stays; **Recover pending dictations** in the tray menu recognizes it later and
adds it to history without typing anywhere. After a crash, the next start rescues partial recordings.

## Interface

A tray icon with a state dot (ready, recording, recognizing) and a menu: copy last dictation, open history, recover
pending dictations, check for updates, quit. The pill (position via `hud-anchor`) never takes focus and lets clicks
through.

## Updates

Velopack, per user, from `https://usetell.app/updates/win-x64`. Because Velopack does not verify signatures itself,
release builds hard-code the source and reject `TELL_UPDATE_URL` and `win-update --feed`; those only work in debug and
`test-update-feed` builds. The installed edition checks a minute after start and then daily, downloads in the
background and applies on next start. A running dictation is never interrupted. The portable edition never goes
online by itself.

## Commands

`tell.exe` without arguments starts the tray app. With arguments it is the `tell` CLI against the Windows data folder
(`status`, `config`, `postprocess`, `transcribe`, `recover`, …, all with `--json`), plus:

- `tell.exe win-selftest [--json]`: storage, permissions, clipboard round-trip with umlauts, hotkey, microphones,
  model and package state. Sends no keys and opens no window.
- `tell.exe win-update`: check for and download an update.

## Build and package

```powershell
$env:RUSTFLAGS = '-C target-feature=+crt-static'
cargo build --release --target x86_64-pc-windows-msvc --features sherpa
./packaging/fetch-model.ps1 -Destination C:\models
dotnet tool install -g vpk
./packaging/package.ps1 -Exe target\x86_64-pc-windows-msvc\release\tell.exe -ModelDir C:\models\parakeet-tdt-0.6b-v3-int8
```

`dist\` then contains `Tell-win-x64-Setup.exe`, `Tell-win-x64-portable.zip`, `SHA256SUMS.txt`, `updates\` (Velopack
feed) and `winget\` (manifest). The model ships next to `tell.exe`; a model in `<data>\models\` or the `model-dir`
setting takes precedence.

## Verify

| What | Where | Command |
|---|---|---|
| Unit and flow tests | Any OS | `cargo test --manifest-path crossplatform/windows/Cargo.toml` |
| Cross-compile, `tell.exe` under Wine, packaging, Velopack lifecycle | Linux | `bash crossplatform/windows/ci/linux-gate.sh --full` |
| Zero-admin E2E as a fresh standard user, signing | GitHub-hosted Windows runner | `.github/workflows/windows-release.yml` |
| Same E2E on a real PC without admin rights | Windows 10/11 | `./e2e/zero-admin-e2e.ps1 -SetupExe … -PortableZip … -AsCurrentUser` |

`-AsCurrentUser` aborts if a Tell folder already exists or Tell is running, and only removes what it installed itself.

## Manual release checklist

Scripts never send keys to real programs or listen to a real microphone, so these are checked by hand:

1. Portable zip on a PC without admin rights: tray icon and pill appear, no UAC prompt.
2. Short dictations in Notepad, Edge, Word, Outlook, VS Code and Windows Terminal: umlauts and € are correct, the
   first syllable is there, AltGr release does not open a menu.
3. A dictation over 400 characters with a word on the clipboard: text pastes, the word is back afterwards. Same with
   rich content on the clipboard: text is typed, the rich content is untouched.
4. Switch windows during recognition: nothing is typed, a notice appears, Ctrl+V has the text. AltGr+Q held for half
   a second does not start a dictation.
5. Release over an elevated console: notice, text on the clipboard.
6. Connect a Bluetooth headset: Tell keeps using the built-in or USB microphone.
7. Dictate for 20 minutes, kill Tell in Task Manager, restart: the recording shows up as pending and can be recovered.
8. `Setup.exe` as a standard user installs and uninstalls without UAC.

## Known limits

- Uninstall keeps `%LocalAppData%\TellData` (history, glossary, model); delete it by hand to remove everything.
- Hotkey and most settings are read at start; restart Tell after `tell.exe config set …`. Microphone settings apply
  from the next dictation.
- App-Shot (`trigger.appshot`) has no effect on Windows yet.
- Pre-roll, early recognition, the speech gate, per-chunk timeouts and the restart after a hung recognition are
  covered by unit/flow tests, cross-compilation and Wine, not yet by real Windows hardware with a microphone.
- x64 only. ARM64 (Snapdragon X) needs its own build and measurements.
