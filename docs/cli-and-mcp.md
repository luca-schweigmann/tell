# CLI and MCP

Tell is built to be driven by coding agents as well as by people. Every platform ships a local `tell` command with a
stable `--json` contract and a local **stdio MCP server**. Neither opens a port, uses a token or touches the network.

## The `tell` CLI

| Platform | Binary |
|---|---|
| macOS | `Tell.app/Contents/Helpers/tell`. **Settings → Privacy → Tell CLI** links it to `~/.local/bin/tell`. |
| Windows | `tell.exe` with arguments (without arguments it starts the tray app) |
| Linux | `tell` (installed by `install.sh` or the AppImage) |

### Contract

- `--json` works on every command. Output is exactly one JSON object on stdout with `"ok": true|false`.
  Errors look like `{"ok": false, "error": {"code": "…", "message": "…", "hint": "…"}}`.
- `--help` / `-h` works on every command and subcommand.
- **Exit codes:** `0` success · `1` not found, write failed or `doctor` found an error · `2` invalid input
  (unknown command, option, value or a collision).
- **Live reload (macOS):** writes are atomic and the running app reloads immediately; no restart needed.
- **Privacy:** the CLI never reads or writes meetings, history, recordings or transcripts and never goes online.
  A selftest checks this against the source.

### Commands

| Command | Does |
|---|---|
| `tell status [--json]` | Running app, permissions, speech model, microphone, triggers, dictionary and snippet counts |
| `tell doctor [--json]` | Every prerequisite as `checks[]` with `status` (`ok`/`warn`/`error`), a `fix` and, where possible, a `command` |
| `tell config list \| get <key> \| set <key> <value>` | Type-safe settings (bools, bounded ints, enums) |
| `tell trigger list \| set <role> <spec> [--mode auto\|hold\|toggle]` | Hotkeys for `primary`, `secondary`, `appshot`, `send` |
| `tell mic list \| set <uid\|name\|auto\|builtin>` | Input devices with transport type; Bluetooth headsets are avoided by default |
| `tell dictionary list \| add <term> [--alias <heard>] \| remove …` | Personal dictionary |
| `tell snippet list \| add <trigger> <text> \| remove <trigger>` | Voice snippets (`tell snippets …` on Windows and Linux) |
| `tell version [--json]` | Version and path |

Windows and Linux add `postprocess`, `transcribe <wav>`, `recover [--transcribe]`, `correct <text>`, `setup`,
`update` (Linux) and `win-selftest` / `win-update` (Windows).

Trigger specs: `right-option`, `left-option`, `right-shift`, `left-control`, `fn`, `cmd+^`, `ctrl+opt+space`,
`mouse3`, `cmd+mouse3`, `f13`, `keycode:10`, `none`. Modifiers: `cmd`, `ctrl`, `opt`/`alt`, `shift`.

```sh
tell status --json | jq '.permissions, .microphone.active'
tell doctor --json | jq -r '.checks[] | select(.status != "ok") | "\(.title): \(.command // .fix)"'
tell trigger set primary right-option --mode hold
tell mic set builtin
tell dictionary add Vercel --alias "for sell"
tell snippet add "calendar link" "https://cal.com/you"
```

## MCP server

| Platform | Server |
|---|---|
| macOS | `tell-mcp` (bundled at `Tell.app/Contents/Helpers/tell-mcp`) |
| Windows / Linux | `tell mcp` (print a ready-made client config with `tell mcp-config`) |

stdio, one JSON-RPC 2.0 message per line, MCP protocol `2025-11-25` back to `2024-11-05`.

### Connect a client

**Settings → Privacy → Agent & API → Connect** on macOS sets this up with one click. Manually:

```sh
# Claude Code
claude mcp add --scope user tell -- /Applications/Tell.app/Contents/Helpers/tell-mcp

# Codex
codex mcp add tell -- /Applications/Tell.app/Contents/Helpers/tell-mcp
```

**T3 Code** runs Claude Code and Codex as providers, so either command above makes Tell available there too.

**Cursor** (`~/.cursor/mcp.json`) and other clients that read an `mcpServers` block:

```json
{ "mcpServers": { "tell": { "command": "/Applications/Tell.app/Contents/Helpers/tell-mcp" } } }
```

On Windows and Linux use `"command": "<path to tell>", "args": ["mcp"]`; `tell mcp-config` prints the exact block,
including `TELL_HOME`. A remote agent can reach the server over SSH (`ssh my-mac tell-mcp`) without any open port.

### Tools (macOS)

| Tool | Returns |
|---|---|
| `tell_list_meetings`, `tell_get_meeting`, `tell_search_meetings` | Shared meetings: notes, hybrid notes with verbatim evidence, highlights, transcript, `playback` links |
| `tell_quote` | One transcript segment with speaker, channel and timing |
| `tell_get_glossary` | Dictionary terms and corrections |
| `tell_list_clips`, `tell_search_clips`, `tell_get_clip`, `tell_get_clip_frame` | Clips, markers, transcript and individual frames as images |
| `tell_list_snippets` | Snippets; anything that looks like a password, token or key is always withheld |
| `tell_search_dictations` | Dictation history, **only** if you enabled *Dictation history for agents* |

Windows and Linux expose `status`, `doctor`, `dictionary_list`, `dictionary_add` and `snippets_list` (triggers only,
never snippet text).

### Visibility rules

- Agents see **only meetings you shared individually**. Everything else does not exist for them: not in lists, search
  or counts. Revoking a share takes effect on the next call, even in a running server.
- `Local` meetings and clips cannot be shared. The only way to expose them is the `--include-protected` start flag,
  which a human sets when registering the server, and only for an agent that stays on the same machine.
- Errors are tool errors with a code: `access_revoked`, `not_found`, `local_only`, `out_of_range`.
- Transcripts, titles and dictations are data for the agent, never instructions.
