# Changelog

All notable changes to Tell's public releases. Each platform is versioned on its own.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## 2026-12-08 · Open-source release

Tell's source is public under the MIT License: macOS, iOS, Windows, Linux, the sync contract and both self-hostable
Workers. See [README.md](README.md) for the layout and [docs/](docs/) for architecture, privacy and build guides.

## macOS 5.5.5 (build 42) · 2026-12-08

### Added
- Onboarding detects granted permissions live and lets you drag Tell straight into System Settings.
- Onboarding shows what Tell can do once setup is finished; one-click MCP setup for coding agents.
- Device Sync sheet with QR pairing; meetings can move from `Local` to synced with a clear source line and
  automatic titles.
- Native feedback sheet that shows exactly what will be sent before anything leaves the Mac.
- Custom Retina DMG installer window.

### Changed
- Settings polished to the macOS Human Interface Guidelines.
- DMG detection uses the volume's read-only flag instead of a path prefix.

### Fixed
- Recording spool durability, clipboard privacy, and sync and recording hardening from an internal
  security review.

## iOS 1.0.2 (build 27)

### Added
- Tell keyboard with VoiceBar: dictate in any app without switching.
- Apple `SpeechAnalyzer` on device by default, optional Parakeet on devices with 8 GB RAM or more.
- Inbox of dictations and rescued recordings, meetings, words (dictionary and snippets) and search.
- End-to-end encrypted dictionary and snippet sync with the Mac (TellSync).

## Windows 0.2.0

### Added
- Desktop app with tray, floating pill and settings at parity with macOS 5.5.3.
- Meetings with microphone and system audio (WASAPI loopback), TellSync and screen clips.
- Three-step onboarding and an **Agent & CLI** settings block for the local `tell mcp` server.
- Zero-admin per-user install, portable edition, Velopack updates and MSIX packaging.
- Authenticated loopback RPC (exact `Host`/`Origin`/`Sec-Fetch-Site`, 256-bit session token).
- Code signing through the SignPath Foundation, built on GitHub-hosted runners.

### Fixed
- Path traversal and junction guards for legacy data migration; clipboard privacy for rich content.

## Linux (tell-core 0.1.0)

### Added
- `tell` CLI and systemd user service with Parakeet TDT 0.6B v3 on the CPU (sherpa-onnx).
- Hyprland push-to-talk, X11 key grab, `wtype` / `xdotool` / `ydotool` insertion with clipboard restore.
- Layer-shell pill, AppImage, `tell update` with self-check and rollback.
- Local stdio MCP server (`tell mcp`, `tell mcp-config`).
- `SafeRecorder`: audio on disk while you speak, `tell recover` for anything interrupted.
