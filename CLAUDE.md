# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A native macOS AppKit app (no Xcode project, no SwiftPM, no tests, no linter) that acts as a generic MCP client for an Ableton MCP server. The whole app is the single file `AbletonMCPDesk.swift`. `AbletonMCPDesk.zip` is the prebuilt, signed app bundle that users download (see README).

## Build

The repo contains only the source and the zipped `.app`; there is no bundle skeleton on disk. To rebuild, unzip the archive to get `AbletonMCPDesk.app` (Info.plist, signature), then compile into it:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc \
  -parse-as-library -swift-version 5 AbletonMCPDesk.swift \
  -o AbletonMCPDesk.app/Contents/MacOS/AbletonMCPDesk
```

`-parse-as-library` is required because the entry point is `@main struct AbletonMCPDesk`. Replacing the binary invalidates the code signature in the bundle, so re-sign (and re-zip, if updating `AbletonMCPDesk.zip`) after rebuilding. Unzip into a scratch directory, not the repo root, to avoid committing the extracted bundle.

## Architecture

Two pieces in `AbletonMCPDesk.swift`:

- **`MCPClient`**: spawns the user-supplied launch command (default `uvx mcp-server-ableton-live@2.0.1`) as a child `Process` and speaks newline-delimited JSON-RPC over its stdin/stdout, using the MCP `2024-11-05` handshake (`initialize` → `notifications/initialized` → `tools/list`). Requests are blocking and matched to responses by id via a lock-protected `pending` map of `DispatchSemaphore`s, and `connect`/`call` run on a background queue and call back on the main queue. Executables are resolved manually (`resolveExecutable`, plus a PATH augmented with Homebrew and `~/.local/bin`) because apps launched from Finder don't inherit the shell PATH. Server stderr is deliberately discarded.
- **`AppDelegate`**: builds the whole UI programmatically (`buildWindow`). After connecting it renders one button per discovered tool, and `selectTool`/`addField` generate input fields from the tool's JSON `inputSchema`. `sendAction` converts field text into typed arguments: object/array fields are parsed as JSON, and blank optional fields are omitted. The launch command persists in `UserDefaults` under `abletonMCPCommand`.

The app contains no Ableton-specific logic. Everything command-related comes from the server's tool list, so supporting new tools means no client changes.
