import XCTest
import AVFoundation
import WhisperCore
@testable import Shepot

final class LanguageTests: XCTestCase {
    @MainActor func testSpeechAndInterfaceAreIndependentAndPersist() throws {
        let suite = "shepot-languages-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let model = AppModel(settings: settings)
        XCTAssertEqual(settings.interfaceLanguage, .russian)
        model.selectLanguage(.french)
        for language in InterfaceLanguage.allCases {
            settings.interfaceLanguage = language
            let restored = AppSettings(defaults: defaults)
            XCTAssertEqual(restored.interfaceLanguage, language)
            XCTAssertEqual(restored.language, .french)
        }
        model.selectLanguage(.spanish)
        XCTAssertEqual(AppSettings(defaults: defaults).interfaceLanguage, .french)
        XCTAssertEqual(AppSettings(defaults: defaults).language, .spanish)
        defaults.set("unknown", forKey: "interfaceLanguage")
        XCTAssertEqual(AppSettings(defaults: defaults).interfaceLanguage, .russian)
    }

    func testEveryInterfaceLanguageHasAllStringsAndFormatArguments() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Shepot")
        let pattern = try NSRegularExpression(pattern: #"L\("([^"]+)""#)
        var keys = Set(AppSection.allCases.map(\.rawValue))
        for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8) as NSString
            for match in pattern.matches(in: code as String, range: NSRange(location: 0, length: code.length)) {
                let key = code.substring(with: match.range(at: 1)).replacingOccurrences(of: "\\n", with: "\n")
                keys.insert(key)
            }
        }
        keys.formUnion(WritingStyle.allCases.map(\.title))
        XCTAssertGreaterThan(keys.count, 280)
        for language in InterfaceLanguage.allCases where language != .russian {
            let bundle = try XCTUnwrap(InterfaceLanguage.catalogs[language])
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
            XCTAssertEqual(Set(table.keys).symmetricDifference(keys), [], language.rawValue)
            for (key, translation) in table {
                XCTAssertFalse(translation.isEmpty)
                XCTAssertEqual(key.components(separatedBy: "%@").count, translation.components(separatedBy: "%@").count, key)
                XCTAssertEqual(language.text(key), translation)
            }
        }
    }

    @MainActor func testSwitchWhileSpeakingAndImmediatelyStop() async throws {
        let recorder = SpeechRecorder()
        let old = FakeSegment("Встреча в пятницу.")
        let next = FakeSegment("À demain.")
        let input = FakeInput(feed: old.feed)
        let pause = Pause()
        old.finishPause = pause
        recorder.begin(old, input: input) { language in
            XCTAssertEqual(language, .french)
            return next
        }
        var checkpoints: [String] = []
        recorder.onCheckpoint = { checkpoints.append($0) }
        old.onText?("Встреча")
        try input.send(0.25)
        var selections = 0
        recorder.select(.french, authorize: { _ in }) { selections += 1 }
        recorder.select(.spanish, authorize: { _ in }) { XCTFail("Overlapping transition") }
        await pause.waitUntilPaused()
        XCTAssertTrue(recorder.switching)
        XCTAssertEqual(selections, 1)
        XCTAssertEqual(input.stops, 0)
        XCTAssertTrue(input.feed === next.feed)
        try input.send(0.5)
        let finish = Task { try await recorder.finish() }
        await Task.yield()
        pause.resume()
        let final = try await finish.value
        XCTAssertEqual(input.stops, 1)
        XCTAssertEqual(old.audio, [0.25])
        XCTAssertEqual(next.audio, [0.5])
        XCTAssertEqual(final, "Встреча в пятницу. À demain.")
        XCTAssertEqual(checkpoints, ["Встреча в пятницу."])
        XCTAssertEqual(recorder.transcript, final)
        XCTAssertFalse(recorder.switching)
        recorder.cancel()
    }

    @MainActor func testMultipleLanguagesKeepOneDraftAndIgnoreStaleResults() async throws {
        let recorder = SpeechRecorder()
        let first = FakeSegment("Hello")
        let second = FakeSegment("Bonjour")
        let third = FakeSegment("Hola")
        let input = FakeInput(feed: first.feed)
        recorder.begin(first, input: input) { $0 == .french ? second : third }
        var saved = ""
        recorder.onCheckpoint = { saved = $0 }
        recorder.select(.french, authorize: { _ in }) {}
        await waitForSelection(recorder)
        second.onText?("Bon")
        first.onText?("old draft")
        XCTAssertEqual(recorder.transcript, "Hello Bon")
        second.onCheckpoint?("Bonjour")
        XCTAssertEqual(saved, "Hello Bonjour")
        recorder.select(.spanish, authorize: { _ in }) {}
        await waitForSelection(recorder)
        third.onText?("Hola")
        XCTAssertEqual(recorder.transcript, "Hello Bonjour Hola")
        let final = try await recorder.finish()
        XCTAssertEqual(final, "Hello Bonjour Hola")
        recorder.cancel()
    }

    @MainActor func testUnavailableLanguageKeepsOriginalRecording() async throws {
        let recorder = SpeechRecorder()
        let first = FakeSegment("Привет")
        let input = FakeInput(feed: first.feed)
        recorder.begin(first, input: input) { _ in throw AppError.message("Offline") }
        recorder.select(.german, authorize: { _ in }) { XCTFail() }
        await waitForSelection(recorder)
        XCTAssertEqual(recorder.status, "Offline")
        recorder.select(.spanish, authorize: { _ in throw AppError.message("Denied") }) { XCTFail() }
        await waitForSelection(recorder)
        XCTAssertEqual(recorder.status, "Denied")
        XCTAssertTrue(input.feed === first.feed)
        XCTAssertEqual(input.stops, 0)
        let result = try await recorder.finish()
        XCTAssertEqual(result, "Привет")
        recorder.cancel()
    }

    @MainActor func testStopBeforePermissionDoesNotWaitOrSendAudio() async throws {
        let recorder = SpeechRecorder()
        let first = FakeSegment("Сохрани")
        let input = FakeInput(feed: first.feed)
        recorder.begin(first, input: input) { _ in XCTFail(); return FakeSegment("") }
        let pause = Pause()
        recorder.select(.german, authorize: { _ in await pause.suspend() }) { XCTFail() }
        await pause.waitUntilPaused()
        let result = try await recorder.finish()
        XCTAssertEqual(result, "Сохрани")
        recorder.cancel()
        pause.resume()
        await Task.yield()
        XCTAssertTrue(input.feed === first.feed)
        XCTAssertFalse(recorder.switching)
    }

    @MainActor func testCancelDuringSwitchCannotReplaceNewSession() async {
        let recorder = SpeechRecorder()
        let first = FakeSegment("Discard")
        let next = FakeSegment("Never starts")
        let pause = Pause()
        first.finishPause = pause
        recorder.begin(first, input: FakeInput(feed: first.feed)) { _ in next }
        recorder.select(.french, authorize: { _ in }) {}
        await pause.waitUntilPaused()
        recorder.cancel()
        let fresh = FakeSegment("New")
        recorder.begin(fresh, input: FakeInput(feed: fresh.feed)) { _ in next }
        fresh.onText?("New")
        pause.resume()
        await Task.yield()
        XCTAssertFalse(next.started)
        XCTAssertEqual(recorder.transcript, "New")
        recorder.cancel()
    }

    @MainActor private func waitForSelection(_ recorder: SpeechRecorder) async {
        for _ in 0..<1000 where recorder.switching { await Task.yield() }
        XCTAssertFalse(recorder.switching)
    }
}

@MainActor private final class Pause {
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() async { await withCheckedContinuation { continuation = $0 } }
    func waitUntilPaused() async {
        for _ in 0..<1000 where continuation == nil { await Task.yield() }
        XCTAssertNotNil(continuation)
    }
    func resume() { continuation?.resume(); continuation = nil }
}

private final class FakeInput: AudioCapture {
    var feed: SpeechAudioFeed
    var stops = 0
    init(feed: SpeechAudioFeed) { self.feed = feed }
    func replaceFeed(with next: SpeechAudioFeed) { feed = next }
    func stop() { stops += 1 }
    func send(_ sample: Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        pcm.frameLength = 1
        pcm.floatChannelData![0][0] = sample
        feed.appendOwned(pcm)
    }
}

@MainActor private final class FakeSegment: SpeechSegment {
    let feed = SpeechAudioFeed()
    let recognitionLabel = "Test"
    let failureMessage = "Test"
    var onText: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onCheckpoint: ((String) -> Void)?
    let result: String
    var started = false
    var audio: [Float] = []
    var finishPause: Pause?
    init(_ result: String) { self.result = result }
    func prepare() async throws {}
    func start() { started = true }
    func finish() async throws -> String {
        if let finishPause { await finishPause.suspend() }
        audio = feed.drainMono()
        return result
    }
    func cancel() {}
}
