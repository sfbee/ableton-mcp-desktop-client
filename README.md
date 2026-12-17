# Ableton MCP Command Desk

A native macOS app that launches an Ableton MCP server over stdio, discovers its available tools, builds input fields from their schemas, and sends the selected command.

## Open the app

Download `AbletonMCPDesk.zip` from this repository, unzip it, and open `AbletonMCPDesk.app`. The launch-command field is prefilled with `uvx mcp-server-ableton-live@2.0.1`; click **Connect** to start the server. Choose a command, fill its fields, and click **Send command**. The launch command is saved in macOS user defaults. Object and array fields accept JSON; blank optional fields are omitted.

The app searches Homebrew and the usual user-local directories for `uvx`, so it can find the executable when launched from Finder.

## Rebuild from source

After unzipping the app archive, from the extracted directory run:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc \
  -parse-as-library -swift-version 5 AbletonMCPDesk.swift \
  -o AbletonMCPDesk.app/Contents/MacOS/AbletonMCPDesk
```

The app uses the MCP `2024-11-05` initialize handshake and newline-delimited JSON-RPC over stdio. The configured MCP server must handle its connection to Ableton Live.
