import Foundation
import Darwin
import OSLog

/// A single dictation owns a private stdio connection. Only the worker touches
/// the process. Recording and the UI never wait for the handshake.
final class LunaSession: @unchecked Sendable {
    let executablePath: String
    private let worker = DispatchQueue(label: "app.shepot.luna", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var consumed = false
    private var connection: LunaConnection?
    private let logger = Logger(subsystem: "app.shepot.mac", category: "Luna")

    init(executablePath: String) {
        self.executablePath = executablePath
        worker.async { [weak self] in
            guard let self, !self.isCancelled else { return }
            let start = ProcessInfo.processInfo.systemUptime
            self.connection = try? LunaConnection.prepare(
                executable: CodexEditor.nativeExecutable(for: executablePath),
                cancelled: { [weak self] in self?.isCancelled ?? true }
            )
            if !self.isCancelled {
                let ready = self.connection != nil
                self.logger.info("Prepared Codex connection: ready=\(ready) elapsed=\(ProcessInfo.processInfo.systemUptime - start)")
            }
        }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let first = lock.withLock {
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if first { worker.async { [self] in connection = nil } }
    }

    /// nil means no turn was submitted. Only then is a one-shot exec safe.
    func edit(_ prompt: String, timeout: TimeInterval) async throws -> String? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                worker.async { [self] in
                    defer { connection = nil }
                    do {
                        guard !isCancelled else { throw CancellationError() }
                        guard !consumed else { throw LunaError.invalidResponse }
                        consumed = true
                        guard let connection, connection.isRunning else {
                            continuation.resume(returning: nil)
                            return
                        }
                        self.logger.info("Submitting final text through prepared Codex session")
                        let text = try connection.edit(prompt, deadline: deadline)
                        guard !isCancelled else { throw CancellationError() }
                        continuation.resume(returning: text)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.cancel() }
    }
}

private enum LunaError: LocalizedError {
    case invalidResponse, timeout

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return L("Сеанс Codex Luna прервался до получения готового текста.")
        case .timeout: return L("Истекло время ожидания Codex Luna.")
        }
    }
}

private final class LunaConnection {
    private typealias Object = [String: Any]
    private static let disabled = ["apps", "plugins", "remote_plugin", "hooks", "memories", "multi_agent",
                                   "shell_snapshot", "shell_tool", "unified_exec", "computer_use", "browser_use",
                                   "skill_mcp_dependency_install"]
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let cancelled: () -> Bool
    private let directory: URL
    private var deadline: TimeInterval
    private var buffer = Data()
    private var threadID = ""
    var isRunning: Bool { process.isRunning }

    static func prepare(executable: String, cancelled: @escaping () -> Bool) throws -> LunaConnection {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        func connect(disabling servers: [String]) throws -> LunaConnection {
            let client = try LunaConnection(deadline: deadline, cancelled: cancelled)
            try client.start(executable, disabling: servers)
            return client
        }
        var server = try connect(disabling: [])
        // app-server has no --ignore-user-config. An empty table is merged with
        // existing MCP entries, so disable each one by name before thread/start.
        let enabled = try server.checkConfiguration()
        if !enabled.isEmpty {
            try server.checkTime()
            server = try connect(disabling: enabled)
            guard try server.checkConfiguration().isEmpty else { throw LunaError.invalidResponse }
        }
        let started = try server.request(3, "thread/start", [
            "model": CodexEditor.model, "modelProvider": "openai", "cwd": server.directory.path,
            "ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only"
        ])
        guard let thread = started["thread"] as? Object, thread["ephemeral"] as? Bool == true,
              let id = thread["id"] as? String, !id.isEmpty,
              started["model"] as? String == CodexEditor.model,
              started["modelProvider"] as? String == "openai", isStandardTier(started["serviceTier"]),
              started["reasoningEffort"] as? String == CodexEditor.effort,
              started["approvalPolicy"] as? String == "never",
              let sandbox = started["sandbox"] as? Object, sandbox["type"] as? String == "readOnly",
              sandbox["networkAccess"] as? Bool == false else { throw LunaError.invalidResponse }
        server.threadID = id
        return server
    }

    private init(deadline: TimeInterval, cancelled: @escaping () -> Bool) throws {
        self.cancelled = cancelled
        self.deadline = deadline
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("shepot-luna-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func start(_ executable: String, disabling servers: [String]) throws {
        let settings = [
            "analytics.enabled=false", "notify=[]", "approval_policy=\"never\"", "sandbox_mode=\"read-only\"",
            "model=\"\(CodexEditor.model)\"", "model_provider=\"openai\"", "model_reasoning_effort=\"\(CodexEditor.effort)\"",
            "history.persistence=\"none\"", "web_search=\"disabled\"", "project_doc_max_bytes=0",
            "developer_instructions=\"\"", "otel.log_user_prompt=false"
        ] + servers.map { "mcp_servers.\($0).enabled=false" }
        process.arguments = ["app-server", "--listen", "stdio://"]
            + settings.flatMap { ["-c", $0] } + Self.disabled.flatMap { ["--disable", $0] }
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = directory
        process.environment = CodexEditor.environment(for: URL(fileURLWithPath: executable))
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try checkTime()
        try process.run()
        for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw LunaError.invalidResponse }
        }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = try request(1, "initialize", ["clientInfo": ["name": "shepot", "title": "Шёпот",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"]])
        try send(["method": "initialized", "params": Object()])
    }

    deinit {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        // Closing stdio ends the only thread. Never block insertion or the next
        // recording waiting for the CLI to exit.
        if process.isRunning {
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    // Codex 0.163 reports nil for standard speed, 0.171 reports "default".
    private static func isStandardTier(_ value: Any?) -> Bool {
        value == nil || value is NSNull || value as? String == "default"
    }

    private func checkConfiguration() throws -> [String] {
        let result = try request(2, "config/read", ["includeLayers": false, "cwd": directory.path])
        guard let config = result["config"] as? Object,
              let features = config["features"] as? Object,
              Self.disabled.allSatisfy({ features[$0] as? Bool == false }),
              config["model_provider"] as? String == "openai",
              let endpoint = config["chatgpt_base_url"] as? String,
              ["https://chatgpt.com/backend-api", "https://chatgpt.com/backend-api/"].contains(endpoint),
              Self.isStandardTier(config["service_tier"]),
              ["openai_base_url", "model_instructions_file", "model_catalog_json"].allSatisfy({
                  config[$0] == nil || config[$0] is NSNull
              }),
              (config["notify"] as? [Any])?.isEmpty == true,
              let servers = config["mcp_servers"] as? [String: Object] else { throw LunaError.invalidResponse }
        let enabled = servers.filter { $0.value["enabled"] as? Bool != false }.map(\.key)
        guard enabled.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil }) else {
            throw LunaError.invalidResponse
        }
        return enabled
    }

    func edit(_ prompt: String, deadline: TimeInterval) throws -> String {
        self.deadline = deadline
        let started = try request(4, "turn/start", [
            "threadId": threadID, "effort": CodexEditor.effort, "input": [["type": "text", "text": prompt]]
        ])
        guard let turn = started["turn"] as? Object, let id = turn["id"] as? String else { throw LunaError.invalidResponse }
        var answer: String?
        while true {
            let event = try receive()
            guard let params = event["params"] as? Object, params["threadId"] as? String == threadID else { continue }
            switch event["method"] as? String {
            case "item/completed":
                guard params["turnId"] as? String == id, let item = params["item"] as? Object,
                      item["type"] as? String == "agentMessage", item["phase"] as? String != "commentary" else { continue }
                answer = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            case "turn/completed":
                guard let final = params["turn"] as? Object, final["id"] as? String == id else { continue }
                guard final["status"] as? String == "completed", let answer, !answer.isEmpty else { throw LunaError.invalidResponse }
                return answer
            default: continue
            }
        }
    }

    private func request(_ id: Int, _ method: String, _ params: Object) throws -> Object {
        try send(["id": id, "method": method, "params": params])
        while true {
            let response = try receive()
            guard response["id"] as? Int == id else { continue }
            guard let result = response["result"] as? Object else { throw LunaError.invalidResponse }
            return result
        }
    }

    private func checkTime() throws {
        if cancelled() { throw CancellationError() }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw LunaError.timeout }
    }

    // Bounded waits on both ends keep cancellation effective even when a CLI
    // stalls during handshake, or stops reading a large transcript.
    private func wait(_ fd: Int32, _ events: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            try checkTime()
            let status = poll(&descriptor, 1, 80)
            if status > 0 { return }
            if status < 0 && errno != EINTR { throw LunaError.invalidResponse }
        }
    }

    private func send(_ object: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(10)
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw LunaError.invalidResponse }
            var offset = 0
            let fd = input.fileHandleForWriting.fileDescriptor
            while offset < bytes.count {
                try wait(fd, POLLOUT)
                let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if n > 0 { offset += n }
                else if errno != EAGAIN && errno != EINTR { throw LunaError.invalidResponse }
            }
        }
    }

    private func receive() throws -> Object {
        while true {
            try checkTime()
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                guard let object = try JSONSerialization.jsonObject(with: line) as? Object,
                      object["method"] == nil || object["id"] == nil else { throw LunaError.invalidResponse }
                return object
            }
            guard buffer.count < 16 * 1024 * 1024 else { throw LunaError.invalidResponse }
            let fd = output.fileHandleForReading.fileDescriptor
            try wait(fd, POLLIN)
            var bytes = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { buffer.append(contentsOf: bytes.prefix(count)) }
            else if count == 0 || (errno != EAGAIN && errno != EINTR) { throw LunaError.invalidResponse }
        }
    }
}
