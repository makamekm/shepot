import Foundation
import XCTest
@testable import Shepot

final class LunaSessionTests: XCTestCase {
    func testLivePreparedLunaPreservesLanguages() async throws {
        guard ProcessInfo.processInfo.environment["SHEPOT_RUN_LIVE_CODEX"] == "1" else {
            throw XCTSkip("Set SHEPOT_RUN_LIVE_CODEX=1 to test prepared Luna connections.")
        }
        let path = try XCTUnwrap(CodexEditor.discoverExecutable())
        let phrases = [
            ("please send the invoice tomorrow before lunch for 42 euros", ["invoice", "tomorrow", "42"]),
            ("bitte schick mir die Rechnung morgen vor 14 Uhr", ["rechnung", "morgen", "14"]),
            ("por favor envía la factura mañana antes de las 14 horas", ["factura", "mañana", "14"]),
            ("merci de m'envoyer la facture demain avant 14 heures", ["facture", "demain", "14"]),
            ("встреча завтра в 14 часов please bring the invoice with you", ["завтра", "14", "invoice"])
        ]
        for (text, markers) in phrases {
            let session = LunaSession(executablePath: path)
            defer { session.cancel() }
            try await Task.sleep(for: .seconds(2.5))
            let started = ContinuousClock.now
            let result = try await session.edit(CodexEditor.prompt(text, style: .clean, dictionary: []), timeout: 30)
            let edited = try XCTUnwrap(result, "Preparation failed, did not use the CLI fallback")
            print("Prepared Luna \(started.duration(to: .now)): \(edited)")
            for marker in markers { XCTAssertTrue(edited.localizedCaseInsensitiveContains(marker), edited) }
        }
    }
}

private final class FakeLuna {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var path: String { directory.appendingPathComponent("codex").path }
    var events: String { (try? String(contentsOf: directory.appendingPathComponent("events"), encoding: .utf8)) ?? "" }

    var execCount: Int { events.split(separator: "\n").filter { $0.hasPrefix("exec ") }.count }

    init(_ mode: String = "success") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = #"""
        #!/bin/sh
        mode='\#(mode)'
        log='\#(directory.path)/events'
        printf '%s\n' "$*" >> "$log"
        if [ "$1" = exec ]; then
            /bin/cat >/dev/null
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Fallback."}}' '{"type":"turn.completed"}'
            exit 0
        fi
        if [ "$mode" = unsupported ]; then exit 2; fi
        IFS= read -r line || exit 1
        printf '%s\n' "$line" >> "$log"
        echo '{"id":1,"result":{}}'
        IFS= read -r line || exit 1
        IFS= read -r line || exit 1
        servers='{}'
        if [ "$mode" = integration ]; then
          servers='{"example":{"enabled":true}}'
          case "$*" in *mcp_servers.example.enabled=false*) servers='{"example":{"enabled":false}}';; esac
        fi
        tier=default
        if [ "$mode" = priority ]; then tier=priority; fi
        printf '{"id":2,"result":{"config":{"service_tier":"%s","features":{"apps":false,"remote_plugin":false,"plugins":false,"hooks":false,"memories":false,"multi_agent":false,"shell_snapshot":false,"shell_tool":false,"unified_exec":false,"computer_use":false,"browser_use":false,"skill_mcp_dependency_install":false},"model_provider":"openai","chatgpt_base_url":"https://chatgpt.com/backend-api/","notify":[],"mcp_servers":%s}}}\n' "$tier" "$servers"
        IFS= read -r line || exit 0
        printf 'prepare %s\n' "$line" >> "$log"
        effort=low
        if [ "$mode" = incompatible ]; then effort=high; fi
        printf '{"id":3,"result":{"thread":{"id":"a","ephemeral":true},"serviceTier":"default","model":"gpt-6-luna","modelProvider":"openai","approvalPolicy":"never","reasoningEffort":"%s","sandbox":{"type":"readOnly","networkAccess":false}}}\n' "$effort"
        IFS= read -r line || exit 0
        printf 'submit %s\n' "$line" >> "$log"
        echo '{"id":4,"result":{"turn":{"id":"b"}}}'
        echo '{"method":"item/completed","params":{"threadId":"a","turnId":"b","item":{"type":"agentMessage","text":"Ready."}}}'
        if [ "$mode" = dropped ]; then exit 0; fi
        if [ "$mode" = stalled ]; then exec /bin/sleep 15; fi
        echo '{"method":"item/completed","params":{"threadId":"old","turnId":"b","item":{"type":"agentMessage","text":"Other thread."}}}'
        echo '{"method":"item/completed","params":{"threadId":"a","turnId":"old","item":{"type":"agentMessage","text":"Other turn."}}}'
        echo '{"method":"item/completed","params":{"threadId":"a","turnId":"b","item":{"type":"agentMessage","phase":"commentary","text":"Not final."}}}'
        echo '{"method":"turn/completed","params":{"threadId":"a","turn":{"id":"b","status":"completed"}}}'
        """#
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    func waitFor(_ event: String) async throws {
        for _ in 0..<200 {
            if events.contains(event) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Missing event \(event)")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

extension LunaSessionTests {
    func testPrepareIsEmptyAndSubmitsOnceWithTheSelectedStyle() async throws {
        let fake = try FakeLuna("integration")
        let session = LunaSession(executablePath: fake.path)
        try await fake.waitFor("prepare ")
        XCTAssertFalse(fake.events.contains("submit "))
        XCTAssertFalse(fake.events.contains("dictation"))
        XCTAssertTrue(fake.events.contains("mcp_servers.example.enabled=false"))
        XCTAssertTrue(fake.events.contains("\"ephemeral\":true"))
        XCTAssertTrue(fake.events.contains("\"model\":\"gpt-6-luna\""))
        let text = try await CodexEditor().edit("Sample phrase", style: .business, dictionary: [.init(spoken: "one", written: "ONE")],
                                                 executablePath: fake.path, session: session)
        XCTAssertEqual(text, "Ready.")
        XCTAssertTrue(fake.events.contains("Sample phrase"))
        XCTAssertTrue(fake.events.contains("ONE"))
        XCTAssertTrue(fake.events.contains("профессионально"))
        XCTAssertTrue(fake.events.contains("\"effort\":\"low\""))
        do {
            _ = try await session.edit("Another phrase", timeout: 1)
            XCTFail("Session reused")
        } catch {}
        XCTAssertEqual(fake.events.components(separatedBy: "submit ").count, 2)
        XCTAssertEqual(fake.execCount, 0)
    }

    func testUnavailableOrIncompatibleServerUsesOneShotCLIOnlyBeforeSubmission() async throws {
        for mode in ["unsupported", "incompatible", "priority"] {
            let fake = try FakeLuna(mode)
            let session = LunaSession(executablePath: fake.path)
            let text = try await CodexEditor().edit("Sample", style: .clean, dictionary: [], executablePath: fake.path, session: session)
            XCTAssertEqual(text, "Fallback.")
            XCTAssertFalse(fake.events.contains("submit "))
            XCTAssertEqual(fake.execCount, 1)
        }
    }

    func testDroppedOrTimedOutTurnNeverResubmitsOrUsesPartialResult() async throws {
        for mode in ["dropped", "stalled"] {
            let fake = try FakeLuna(mode)
            let session = LunaSession(executablePath: fake.path)
            try await fake.waitFor("prepare ")
            do {
                _ = try await CodexEditor().edit("Original", style: .clean, dictionary: [], executablePath: fake.path,
                                                 timeout: 0.3, session: session)
                XCTFail("Accepted an incomplete turn")
            } catch { XCTAssertFalse(error.localizedDescription.contains("Original")) }
            XCTAssertEqual(fake.events.components(separatedBy: "submit ").count, 2)
            XCTAssertEqual(fake.execCount, 0)
        }
    }

    func testCancelDuringTurnStopsWaiting() async throws {
        let fake = try FakeLuna("stalled")
        let session = LunaSession(executablePath: fake.path)
        let task = Task { try await session.edit("Test prompt", timeout: 10) }
        try await fake.waitFor("submit ")
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    @MainActor func testWarmupRequiresLunaAndRecordingAndSkipsCancelledDraft() async throws {
        let domain = "shepot-prep-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fake = try FakeLuna()
        let settings = AppSettings(defaults: defaults)
        settings.saveHistory = false
        settings.codexPath = fake.path
        let app = AppModel(settings: settings)
        app.prepareEditing()
        app.phase = .recording
        settings.useAI = false
        app.prepareEditing()
        settings.useAI = true
        settings.editorBackend = .openAI
        app.prepareEditing()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(fake.events.isEmpty)
        settings.editorBackend = .codexLuna
        app.prepareEditing()
        try await fake.waitFor("prepare ")
        app.recorder.transcript = "Частный черновик"
        app.cancel()
        XCTAssertFalse(fake.events.contains("submit "))
        XCTAssertFalse(fake.events.contains("Частный черновик"))
        XCTAssertEqual(app.phase, .idle)

        app.phase = .recording
        app.prepareEditing()
        app.recorder.transcript = "Пропустить обработку"
        app.finish()
        app.skipEditing()
        for _ in 0..<100 where app.phase == .processing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(fake.events.contains("submit "))
        XCTAssertEqual(app.lastText, "Пропустить обработку.")

        app.phase = .recording
        app.prepareEditing()
        app.recorder.transcript = "Сбой микрофона"
        app.finish(interruption: "Отключён")
        for _ in 0..<100 where app.phase == .processing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(fake.events.contains("submit "))
        XCTAssertEqual(app.lastText, "Сбой микрофона.")

        app.cancel()
        app.phase = .recording
        app.prepareEditing()
        app.recorder.transcript = "Готовый текст"
        app.finish()
        for _ in 0..<300 where app.phase == .processing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(fake.events.components(separatedBy: "submit ").count, 2)
        XCTAssertEqual(fake.execCount, 0)
        XCTAssertEqual(app.lastText, "Ready.")
    }
}
