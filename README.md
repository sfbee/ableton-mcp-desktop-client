# Ableton MCP Command Desk

A native macOS app that launches an Ableton MCP server over stdio, discovers
its available tools, builds input fields from their schemas, and sends the
selected command.

## Open the app

Double-click `outputs/AbletonMCPDesk.app`. The launch-command field is prefilled
with `uvx mcp-server-ableton-live@2.0.1`; click **Connect** to start it. Choose
a command, fill its fields, and click **Send command**. The launch command is
saved in macOS user defaults. Object and array fields accept JSON; blank
optional fields are omitted.

Example launch command:

The app searches Homebrew and the usual user-local directories for `uvx`, so it
can find the executable even when launched from Finder.

## Rebuild from source

On a Mac with Xcode installed, from this directory run:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc \
  -parse-as-library -swift-version 5 AbletonMCPDesk.swift \
  -o outputs/AbletonMCPDesk.app/Contents/MacOS/AbletonMCPDesk
```

The app uses the MCP `2024-11-05` initialize handshake and newline-delimited
JSON-RPC over stdio. The configured MCP server must handle its connection to
Ableton Live.
