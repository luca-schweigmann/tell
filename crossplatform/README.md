# Tell for Windows and Linux

Tell's Windows and Linux apps share one Rust core. They follow the same rules as the Swift apps on macOS and iOS:
speech recognition on device, audio on disk while you speak, text saved before it is inserted, no Python and no
background service other than Tell itself.

| Folder | What |
|---|---|
| [`tell-core-rs/`](tell-core-rs/) | Library `tell_core` and the `tell` binary: post-processing, glossary and snippets, `SafeRecorder`, ASR, platform traits, agent CLI, `tell mcp` |
| [`windows/`](windows/) | `tell.exe` for Windows 10/11 x64: tray, pill, WASAPI capture, updates, packaging |
| [`linux/`](linux/) | Installer, systemd user service, layer-shell pill, AppImage, headless E2E scripts |
| [`bench/`](bench/) | ASR benchmark harness used to choose the defaults below |

## Speech recognition

NVIDIA Parakeet TDT 0.6B v3 through [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) on ONNX Runtime (CPU),
greedy decoding, one recognizer kept warm for the lifetime of the process.

| Target | Model | Threads | Chunks | Why |
|---|---|---|---|---|
| x86-64 desktop/laptop, ≥ 8 GB RAM | FP32 | physical cores (max. 8) | 30 s, cut in the quietest 100 ms of the last 5 s | Fastest and most accurate on CPUs without VNNI |
| ≤ 4 GB RAM or 2 cores | INT8 | = cores | 15–30 s, recognized while speaking | FP32 weights alone need 2.4 GB |
| ARM64 (Snapdragon X) | INT8 default, FP32 optional | performance cores | 30 s | ARM INT8 kernels are fast |

Measured on a Ryzen 5 3600 (6 cores, Linux, CPU only) with the recommended FP32 setup: **RTF 0.053**. A 5-second
dictation is ready **0.34 s** after key-up; a 90-second note leaves **0.9 s** of work after key-up because earlier
chunks are recognized while you speak. FP32 output was bit-identical across x86-64 and ARM64; INT8 output differs per
instruction set and costs 2.6–5 WER points on Zen 2.

## Post-processing parity

The Rust port of `LocalPostprocess`, `ContextDisambiguator`, `TermSnapper` and correction learning is checked against
the frozen Swift oracle `TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json`: **375/375 cases, zero
deviations**. `glossary.json` and `snippets.json` use the exact macOS file format, so files round-trip byte for byte.

## Linux

- **Hotkey.** Wayland does not allow global key listening, so Tell picks a backend automatically (`tell doctor` shows
  which): Hyprland `bind`/`bindr` sending `tell trigger down|up` to the service socket (true push-to-talk), X11
  `XGrabKey` in the service, and on GNOME/KDE Wayland a key bound to `tell dictate toggle` until the GlobalShortcuts
  portal is wired up. No raw `/dev/input` access.
- **Insertion.** `wl-copy` + `wtype` (or `xdotool` on X11, `ydotool` on GNOME/KDE), with the previous clipboard saved
  and restored. Text is always saved before insertion.
- **Microphone.** PipeWire; Bluetooth sources are never picked automatically (HFP would force 16 kHz mono playback).
- **GPU.** Not used. At RTF < 0.1 on the CPU it does not pay off for dictation.

Install and usage: [`linux/README.md`](linux/README.md).

## Windows

See [`windows/README.md`](windows/README.md): zero-admin install, portable mode, the dictation path, updates,
packaging and known limits.

## Build and test

```sh
cargo test --manifest-path crossplatform/tell-core-rs/Cargo.toml
cargo test --manifest-path crossplatform/windows/Cargo.toml
cargo build --release --features sherpa --manifest-path crossplatform/tell-core-rs/Cargo.toml
```

`cargo check --all-targets` also passes for `x86_64-pc-windows-gnu`, `aarch64-pc-windows-msvc` and
`x86_64-unknown-linux-gnu`. Real hotkey, microphone and paste behaviour is verified by hand; automated tests use a
mocked command runner and never send keystrokes.

## Benchmarks

`bench/bench_sherpa.py` (needs `sherpa-onnx` and `numpy`) measures cold start, latency per length class, RTF and peak
RSS for a model directory and a folder of 16 kHz WAVs; `bench/run_rust_tell.py` does the same through the real `tell`
binary. Bring your own recordings: audio and transcripts are never part of this repository. `bench/score_poc.py`
expects an external WER scorer and is kept for reference.

```sh
python bench/bench_sherpa.py --model-dir models/v3-fp32 --threads 6 --chunk-s 30 --wav-dir wav --out out/fp32.json
```
