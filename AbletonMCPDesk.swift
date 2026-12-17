import AppKit
import Foundation

struct MCPTool {
    let name: String
    let description: String
    let schema: [String: Any]
    var properties: [String: [String: Any]] { schema["properties"] as? [String: [String: Any]] ?? [:] }
    var required: Set<String> { Set(schema["required"] as? [String] ?? []) }
}

struct ClientError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class MCPClient {
    private var process: Process?
    private var inputPipe: Pipe?
    private var requestID = 0
    private let lock = NSLock()
    private var pending: [Int: (DispatchSemaphore, [String: Any]?)] = [:]
    private var readBuffer = Data()

    func connect(command: String, completion: @escaping (Result<([String: Any], [MCPTool]), Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let parts = try Self.splitCommand(command)
                guard let executable = parts.first else { throw ClientError("Enter the command that starts your MCP server.") }
                self.stop()
                let child = Process()
                let resolved = Self.resolveExecutable(executable)
                guard let resolved else { throw ClientError("Could not find ‘\(executable)’ on PATH. Install it or use its full path.") }
                child.executableURL = URL(fileURLWithPath: resolved)
                child.arguments = Array(parts.dropFirst())
                var environment = ProcessInfo.processInfo.environment
                let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")]
                environment["PATH"] = (extraPaths + (environment["PATH"] ?? "").split(separator: ":").map(String.init)).joined(separator: ":")
                child.environment = environment
                let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
                try child.run()
                self.lock.lock(); self.process = child; self.inputPipe = stdin; self.readBuffer = Data(); self.lock.unlock()
                stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    if !data.isEmpty { self?.consume(data) }
                }
                stderr.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
                let initResult = try self.request("initialize", params: [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [:] as [String: Any],
                    "clientInfo": ["name": "Ableton MCP Command Desk", "version": "1.0.0"]
                ])
                self.notify("notifications/initialized")
                let listing = try self.request("tools/list", params: [:])
                let tools = (listing["tools"] as? [[String: Any]] ?? []).compactMap { raw -> MCPTool? in
                    guard let name = raw["name"] as? String else { return nil }
                    return MCPTool(name: name, description: raw["description"] as? String ?? "", schema: raw["inputSchema"] as? [String: Any] ?? [:])
                }
                DispatchQueue.main.async { completion(.success((initResult["serverInfo"] as? [String: Any] ?? [:], tools))) }
            } catch {
                self.stop()
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func call(_ name: String, arguments: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try self.request("tools/call", params: ["name": name, "arguments": arguments])
                DispatchQueue.main.async { completion(.success(result)) }
            } catch { DispatchQueue.main.async { completion(.failure(error)) } }
        }
    }

    func stop() {
        lock.lock(); let old = process; process = nil; inputPipe = nil; lock.unlock()
        if let old, old.isRunning { old.terminate() }
    }

    private func consume(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        readBuffer.append(data)
        while let newline = readBuffer.firstIndex(of: 10) {
            let line = Data(readBuffer[..<newline]); readBuffer.removeSubrange(...newline)
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let id = (message["id"] as? NSNumber)?.intValue, var item = pending[id] else { continue }
            item.1 = message; pending[id] = item; item.0.signal()
        }
    }

    private func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
        lock.lock(); requestID += 1; let id = requestID
        let semaphore = DispatchSemaphore(value: 0); pending[id] = (semaphore, nil)
        let pipe = inputPipe; lock.unlock()
        guard let pipe else { throw ClientError("The MCP server is not running.") }
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        guard JSONSerialization.isValidJSONObject(message) else { throw ClientError("Could not encode the MCP request.") }
        var bytes = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]); bytes.append(10)
        do { try pipe.fileHandleForWriting.write(contentsOf: bytes) }
        catch { lock.lock(); pending.removeValue(forKey: id); lock.unlock(); throw error }
        guard semaphore.wait(timeout: .now() + 20) == .success else {
            lock.lock(); pending.removeValue(forKey: id); lock.unlock()
            throw ClientError("Timed out waiting for the MCP server.")
        }
        lock.lock(); let response = pending.removeValue(forKey: id)?.1; lock.unlock()
        guard let response else { throw ClientError("The MCP server closed the connection.") }
        if let error = response["error"] as? [String: Any] {
            throw ClientError("\(error["message"] as? String ?? "MCP request failed") (code \(error["code"] ?? "?"))")
        }
        return response["result"] as? [String: Any] ?? [:]
    }

    private func notify(_ method: String) {
        lock.lock(); let pipe = inputPipe; lock.unlock()
        guard let pipe, let data = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method]) else { return }
        var line = data; line.append(10); try? pipe.fileHandleForWriting.write(contentsOf: line)
    }

    private static func splitCommand(_ text: String) throws -> [String] {
        var words: [String] = [], word = "", quote: Character?, escaped = false
        for character in text {
            if escaped { word.append(character); escaped = false; continue }
            if character == "\\", quote != "'" { escaped = true; continue }
            if let active = quote { if character == active { quote = nil } else { word.append(character) }; continue }
            if character == "'" || character == "\"" { quote = character; continue }
            if character.isWhitespace { if !word.isEmpty { words.append(word); word = "" } }
            else { word.append(character) }
        }
        if escaped { word.append("\\") }
        if quote != nil { throw ClientError("The launch command has an unmatched quote.") }
        if !word.isEmpty { words.append(word) }
        return words
    }

    private static func resolveExecutable(_ name: String) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = ["/opt/homebrew/bin", "/usr/local/bin", (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")] + paths
        for directory in candidates {
            let path = (directory as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let client = MCPClient()
    private var window: NSWindow!
    private var commandField: NSTextField!
    private var statusLabel: NSTextField!
    private var resultView: NSTextView!
    private var toolStack: NSStackView!
    private var formStack: NSStackView!
    private var formScroll: NSScrollView!
    private var formHost: NSView!
    private var sendButton: NSButton!
    private var connectButton: NSButton!
    private var tools: [MCPTool] = []
    private var selectedTool: MCPTool?
    private var controls: [String: NSView] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Ableton MCP Command Desk"
        window.center(); window.minSize = NSSize(width: 820, height: 600)
        let root = NSStackView(); root.orientation = .vertical; root.alignment = .leading; root.distribution = .fill; root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 18),
            root.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -18)
        ])

        let title = NSTextField(labelWithString: "Ableton MCP Command Desk")
        title.font = .systemFont(ofSize: 22, weight: .bold)
        let subtitle = NSTextField(labelWithString: "Choose a tool, enter its values, send it to Live.")
        subtitle.font = .systemFont(ofSize: 12); subtitle.textColor = .secondaryLabelColor
        let titleColumn = vertical([title, subtitle], spacing: 3)
        statusLabel = NSTextField(labelWithString: "Not connected")
        statusLabel.alignment = .right; statusLabel.textColor = .secondaryLabelColor
        let header = horizontal([titleColumn, spacer(), statusLabel], spacing: 12)
        root.addArrangedSubview(header); header.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let connection = NSBox(); connection.boxType = .custom; connection.title = "MCP Server Connection"; connection.titleFont = .systemFont(ofSize: 11, weight: .bold)
        let connectionBody = NSStackView(); connectionBody.orientation = .vertical; connectionBody.spacing = 7; connectionBody.translatesAutoresizingMaskIntoConstraints = false
        commandField = NSTextField(); commandField.placeholderString = "python3 /path/to/ableton_mcp_server.py"
        let savedCommand = UserDefaults.standard.string(forKey: "abletonMCPCommand")?.trimmingCharacters(in: .whitespacesAndNewlines)
        commandField.stringValue = (savedCommand?.isEmpty == false ? savedCommand! : "uvx mcp-server-ableton-live@2.0.1")
        commandField.target = self; commandField.action = #selector(connectAction)
        connectButton = NSButton(title: "Connect", target: self, action: #selector(connectAction)); connectButton.bezelStyle = .rounded
        let commandRow = horizontal([commandField, connectButton], spacing: 8)
        let hint = NSTextField(labelWithString: "Enter the executable and arguments you use to start your MCP server. It must use stdio.")
        hint.font = .systemFont(ofSize: 11); hint.textColor = .secondaryLabelColor
        connectionBody.addArrangedSubview(commandRow); connectionBody.addArrangedSubview(hint)
        connection.addSubview(connectionBody)
        NSLayoutConstraint.activate([
            connectionBody.leadingAnchor.constraint(equalTo: connection.leadingAnchor, constant: 10), connectionBody.trailingAnchor.constraint(equalTo: connection.trailingAnchor, constant: -10),
            connectionBody.topAnchor.constraint(equalTo: connection.topAnchor, constant: 8), connectionBody.bottomAnchor.constraint(equalTo: connection.bottomAnchor, constant: -8),
            connectButton.widthAnchor.constraint(equalToConstant: 100), commandField.heightAnchor.constraint(equalToConstant: 30)
        ])
        root.addArrangedSubview(connection); connection.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let sidebar = NSBox(); sidebar.boxType = .custom; sidebar.title = "Commands"; sidebar.titleFont = .systemFont(ofSize: 12, weight: .bold)
        toolStack = NSStackView(); toolStack.orientation = .vertical; toolStack.alignment = .width; toolStack.spacing = 5; toolStack.translatesAutoresizingMaskIntoConstraints = false
        let toolScroll = NSScrollView(); toolScroll.hasVerticalScroller = true; toolScroll.documentView = toolStack; toolScroll.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(toolScroll)
        NSLayoutConstraint.activate([toolScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8), toolScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8), toolScroll.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 22), toolScroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8), toolStack.widthAnchor.constraint(equalTo: toolScroll.contentView.widthAnchor)])
        sidebar.widthAnchor.constraint(equalToConstant: 265).isActive = true

        formStack = NSStackView(); formStack.orientation = .vertical; formStack.alignment = .leading; formStack.spacing = 12; formStack.translatesAutoresizingMaskIntoConstraints = false
        formScroll = NSScrollView(); formScroll.hasVerticalScroller = true; formScroll.documentView = formStack; formScroll.translatesAutoresizingMaskIntoConstraints = false
        formHost = NSView(); formHost.translatesAutoresizingMaskIntoConstraints = false; formHost.addSubview(formScroll)
        NSLayoutConstraint.activate([formScroll.leadingAnchor.constraint(equalTo: formHost.leadingAnchor), formScroll.trailingAnchor.constraint(equalTo: formHost.trailingAnchor), formScroll.topAnchor.constraint(equalTo: formHost.topAnchor), formScroll.bottomAnchor.constraint(equalTo: formHost.bottomAnchor), formStack.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor)])
        let detail = NSBox(); detail.boxType = .custom; detail.title = "Selected Command"; detail.titleFont = .systemFont(ofSize: 12, weight: .bold)
        let detailStack = NSStackView(); detailStack.orientation = .vertical; detailStack.alignment = .leading; detailStack.spacing = 8; detailStack.translatesAutoresizingMaskIntoConstraints = false
        sendButton = NSButton(title: "Send command", target: self, action: #selector(sendAction)); sendButton.bezelStyle = .rounded; sendButton.isEnabled = false
        let sendRow = horizontal([spacer(), sendButton], spacing: 8)
        detailStack.addArrangedSubview(formHost); detailStack.addArrangedSubview(sendRow)
        detail.addSubview(detailStack)
        NSLayoutConstraint.activate([detailStack.leadingAnchor.constraint(equalTo: detail.leadingAnchor, constant: 10), detailStack.trailingAnchor.constraint(equalTo: detail.trailingAnchor, constant: -10), detailStack.topAnchor.constraint(equalTo: detail.topAnchor, constant: 22), detailStack.bottomAnchor.constraint(equalTo: detail.bottomAnchor, constant: -8), formHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 200), sendRow.widthAnchor.constraint(equalTo: detailStack.widthAnchor)])
        let middle = horizontal([sidebar, detail], spacing: 12)
        root.addArrangedSubview(middle); middle.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        middle.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        sidebar.heightAnchor.constraint(equalTo: middle.heightAnchor).isActive = true
        detail.heightAnchor.constraint(equalTo: middle.heightAnchor).isActive = true

        let resultBox = NSBox(); resultBox.boxType = .custom; resultBox.title = "Request / Response"; resultBox.titleFont = .systemFont(ofSize: 12, weight: .bold)
        resultView = NSTextView(); resultView.isEditable = false; resultView.font = .monospacedSystemFont(ofSize: 11, weight: .regular); resultView.string = "No command sent yet."
        let resultScroll = NSScrollView(); resultScroll.hasVerticalScroller = true; resultScroll.documentView = resultView; resultScroll.translatesAutoresizingMaskIntoConstraints = false
        let copyButton = NSButton(title: "Copy JSON", target: self, action: #selector(copyAction)); copyButton.bezelStyle = .rounded
        let resultBody = NSStackView(); resultBody.orientation = .vertical; resultBody.alignment = .leading; resultBody.spacing = 6; resultBody.translatesAutoresizingMaskIntoConstraints = false
        resultBody.addArrangedSubview(resultScroll); resultBody.addArrangedSubview(horizontal([spacer(), copyButton], spacing: 8))
        resultBox.addSubview(resultBody)
        NSLayoutConstraint.activate([resultBody.leadingAnchor.constraint(equalTo: resultBox.leadingAnchor, constant: 10), resultBody.trailingAnchor.constraint(equalTo: resultBox.trailingAnchor, constant: -10), resultBody.topAnchor.constraint(equalTo: resultBox.topAnchor, constant: 22), resultBody.bottomAnchor.constraint(equalTo: resultBox.bottomAnchor, constant: -8), resultScroll.heightAnchor.constraint(equalToConstant: 130), resultBody.widthAnchor.constraint(equalTo: resultBox.widthAnchor, constant: -20)])
        root.addArrangedSubview(resultBox); resultBox.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        resultBox.heightAnchor.constraint(equalToConstant: 175).isActive = true
        middle.setContentHuggingPriority(.defaultLow, for: .vertical); middle.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        window.makeKeyAndOrderFront(nil)
        showWelcome()
    }

    private func vertical(_ views: [NSView], spacing: CGFloat) -> NSStackView { let v = NSStackView(views: views); v.orientation = .vertical; v.alignment = .leading; v.spacing = spacing; return v }
    private func horizontal(_ views: [NSView], spacing: CGFloat) -> NSStackView { let v = NSStackView(views: views); v.orientation = .horizontal; v.alignment = .centerY; v.spacing = spacing; return v }
    private func spacer() -> NSView { let view = NSView(); view.setContentHuggingPriority(.defaultLow, for: .horizontal); view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); return view }
    private func clearStack(_ stack: NSStackView) { for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() } }

    private func showWelcome() {
        clearStack(formStack); controls = [:]
        let label = NSTextField(wrappingLabelWithString: "Connect to your MCP server to load its tools and input fields.")
        label.textColor = .secondaryLabelColor; formStack.addArrangedSubview(label)
    }

    @objc private func connectAction() {
        let command = commandField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(command, forKey: "abletonMCPCommand")
        connectButton.isEnabled = false; statusLabel.stringValue = "Starting MCP server…"
        client.connect(command: command) { [weak self] result in
            guard let self else { return }
            self.connectButton.isEnabled = true
            switch result {
            case .success(let (serverInfo, tools)):
                self.tools = tools; self.statusLabel.stringValue = "Connected\(serverInfo["name"].map { " to \($0)" } ?? "") · \(tools.count) commands"
                self.renderToolList()
                if let first = tools.first { self.selectTool(first) } else { self.showWelcome() }
            case .failure(let error):
                self.statusLabel.stringValue = "Connection failed"; self.showResponse(error.localizedDescription)
            }
        }
    }

    private func renderToolList() {
        clearStack(toolStack)
        for tool in tools {
            let button = NSButton(title: tool.name, target: self, action: #selector(toolButtonAction(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(tool.name); button.alignment = .left; button.bezelStyle = .rounded
            button.setButtonType(.momentaryPushIn); button.toolTip = tool.description
            toolStack.addArrangedSubview(button)
        }
    }

    @objc private func toolButtonAction(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, let tool = tools.first(where: { $0.name == name }) else { return }
        selectTool(tool)
    }

    private func selectTool(_ tool: MCPTool) {
        selectedTool = tool; controls = [:]; clearStack(formStack)
        let name = NSTextField(labelWithString: tool.name); name.font = .monospacedSystemFont(ofSize: 17, weight: .bold)
        let description = NSTextField(wrappingLabelWithString: tool.description.isEmpty ? "No description provided by the server." : tool.description)
        description.textColor = .secondaryLabelColor
        formStack.addArrangedSubview(name); formStack.addArrangedSubview(description)
        for key in tool.properties.keys.sorted() { addField(key, schema: tool.properties[key] ?? [:], required: tool.required.contains(key)) }
        sendButton.isEnabled = true
        if tool.properties.isEmpty { formStack.addArrangedSubview(NSTextField(labelWithString: "This command has no input fields.")) }
        formScroll.contentView.scroll(to: .zero); formScroll.reflectScrolledClipView(formScroll.contentView)
    }

    private func addField(_ name: String, schema: [String: Any], required: Bool) {
        let type = schema["type"] as? String ?? "string"
        let label = NSTextField(labelWithString: name + (required ? " *" : "")); label.font = .systemFont(ofSize: 12, weight: .semibold)
        let control: NSView
        if type == "boolean" {
            let check = NSButton(checkboxWithTitle: "True", target: nil, action: nil); check.state = (schema["default"] as? Bool ?? false) ? .on : .off; control = check
        } else if let options = schema["enum"] as? [String] {
            let popup = NSPopUpButton(); popup.addItems(withTitles: options)
            if let value = schema["default"] as? String { popup.selectItem(withTitle: value) }
            control = popup
        } else if type == "object" || type == "array" || (schema["format"] as? String) == "multiline" {
            let text = NSTextView(); text.font = .monospacedSystemFont(ofSize: 11, weight: .regular); text.string = defaultText(schema, type: type)
            let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = text; scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true; control = scroll
        } else {
            let field = NSTextField(); field.stringValue = defaultText(schema, type: type); field.placeholderString = (schema["examples"] as? [String])?.first; control = field
        }
        if let help = schema["description"] as? String, !help.isEmpty {
            let helpLabel = NSTextField(wrappingLabelWithString: help); helpLabel.font = .systemFont(ofSize: 10); helpLabel.textColor = .secondaryLabelColor; formStack.addArrangedSubview(helpLabel)
        }
        formStack.addArrangedSubview(label); formStack.addArrangedSubview(control)
        control.widthAnchor.constraint(equalTo: formStack.widthAnchor, constant: -12).isActive = true
        controls[name] = control
    }

    private func defaultText(_ schema: [String: Any], type: String) -> String {
        if let value = schema["default"] {
            if type == "object" || type == "array", JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) { return String(data: data, encoding: .utf8) ?? (type == "array" ? "[]" : "{}") }
            if let string = value as? String { return string }
            return String(describing: value)
        }
        return type == "object" ? "{}" : (type == "array" ? "[]" : "")
    }

    @objc private func sendAction() {
        guard let tool = selectedTool else { return }
        var arguments: [String: Any] = [:]
        for (name, schema) in tool.properties {
            let type = schema["type"] as? String ?? "string"
            guard let control = controls[name] else { continue }
            if let checkbox = control as? NSButton, type == "boolean" { arguments[name] = checkbox.state == .on; continue }
            let raw: String
            if let popup = control as? NSPopUpButton { raw = popup.titleOfSelectedItem ?? "" }
            else if let field = control as? NSTextField { raw = field.stringValue }
            else if let scroll = control as? NSScrollView, let text = scroll.documentView as? NSTextView { raw = text.string }
            else { continue }
            if raw.isEmpty && !tool.required.contains(name) { continue }
            if raw.isEmpty { showResponse("Fill in the required field ‘\(name)’." ); return }
            if type == "object" || type == "array" {
                guard let data = raw.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: data), (type == "object" ? parsed is [String: Any] : parsed is [Any]) else { showResponse("\(name) must contain valid JSON of type \(type)." ); return }
                arguments[name] = parsed
            } else if type == "integer" {
                guard let value = Int(raw) else { showResponse("\(name) must be a whole number."); return }; arguments[name] = value
            } else if type == "number" {
                guard let value = Double(raw) else { showResponse("\(name) must be a number."); return }; arguments[name] = value
            } else { arguments[name] = raw }
        }
        sendButton.isEnabled = false; statusLabel.stringValue = "Sending \(tool.name)…"
        client.call(tool.name, arguments: arguments) { [weak self] result in
            guard let self else { return }
            self.sendButton.isEnabled = true
            switch result {
            case .success(let response):
                let request: [String: Any] = ["jsonrpc": "2.0", "method": "tools/call", "params": ["name": tool.name, "arguments": arguments]]
                self.showResponse(Self.pretty(["request": request, "response": response])); self.statusLabel.stringValue = "Command completed"
            case .failure(let error): self.showResponse(error.localizedDescription); self.statusLabel.stringValue = "Command failed"
            }
        }
    }

    @objc private func copyAction() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(resultView.string, forType: .string); statusLabel.stringValue = "Copied result" }
    private func showResponse(_ text: String) { resultView.string = text }
    private static func pretty(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return String(describing: value) }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

@main
struct AbletonMCPDesk {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
