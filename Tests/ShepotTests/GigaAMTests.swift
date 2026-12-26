import AVFoundation
import XCTest
@testable import Shepot

final class GigaAMTests: XCTestCase {
    @MainActor func testExistingLanguagesAndPermissionRequirements() {
        let domain = "shepot-gigaam-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = AppSettings(defaults: defaults)
        let model = AppModel(settings: settings)
        model.microphone = true
        model.speechPermission = false
        XCTAssertEqual(settings.language, .russianEnglish)
        XCTAssertTrue(model.recordingAccessGranted)
        for locale in ["ru-RU", "en-US", "en-GB"] {
            defaults.set(locale, forKey: "language")
            XCTAssertEqual(AppSettings(defaults: defaults).language, .russianEnglish)
        }
        for language in [SpeechLanguage.german, .spanish, .french] {
            settings.language = language
            XCTAssertFalse(model.recordingAccessGranted)
            XCTAssertEqual(AppSettings(defaults: defaults).language, language)
        }
        model.speechPermission = true
        XCTAssertTrue(model.recordingAccessGranted)
        settings.language = .russianEnglish
        model.microphone = false
        XCTAssertFalse(model.recordingAccessGranted)
    }

    func testDrainCopiesNewSamplesInOrderWithoutReplayingOldAudio() throws {
        let feed = SpeechAudioFeed()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        buffer.frameLength = 2
        for sample: Float in [0.25, 0.5] {
            buffer.floatChannelData![0].initialize(repeating: sample, count: 2)
            feed.append(buffer)
        }
        XCTAssertEqual(feed.drainMono(), [0.25, 0.25, 0.5, 0.5])
        XCTAssertTrue(feed.drainMono().isEmpty)
        XCTAssertEqual(feed.bufferedDuration, 0)
    }

    @MainActor func testEarlyStopAndEmptyHypothesisKeepSpeech() async throws {
        var calls = 0
        let session = GigaAMSession(sampleRate: 100) { samples, _ in
            calls += 1
            return samples.count == 50 ? "Привет" : ""
        }
        try await session.update(Array(repeating: 1, count: 50), final: true) { _ in XCTFail() }
        XCTAssertEqual(session.text, "Привет")
        XCTAssertEqual(calls, 1)

        let preview = GigaAMSession(sampleRate: 100) { samples, _ in samples.count == 100 ? "Мысль" : "" }
        try await preview.update(Array(repeating: 1, count: 100), final: false) { _ in XCTFail() }
        try await preview.update([0], final: true) { _ in XCTFail() }
        XCTAssertEqual(preview.text, "Мысль")
    }

    @MainActor func testFinalReusesCurrentPreviewButDecodesAnyNewSpeech() async throws {
        for tail: [Float] in [[], [0, 0], [0, 0.1]] {
            var calls = 0
            let session = GigaAMSession(sampleRate: 100) { _, _ in
                calls += 1
                return calls == 1 ? "Первое" : "Первое слово"
            }
            try await session.update([1] + Array(repeating: 0, count: 40), final: false) { _ in XCTFail() }
            try await session.update(tail, final: true) { _ in XCTFail() }
            let moreSpeech = tail.contains(0.1)
            XCTAssertEqual(calls, moreSpeech ? 2 : 1)
            XCTAssertEqual(session.text, moreSpeech ? "Первое слово" : "Первое")
        }
    }

    @MainActor func testFailedPreviewIsRetriedOnStopEvenWithNoNewAudio() async throws {
        var calls = 0
        let session = GigaAMSession(sampleRate: 100) { _, _ in
            calls += 1
            if calls == 1 { throw AppError.message("retry") }
            return "Вторая попытка"
        }
        do {
            try await session.update([1], final: false) { _ in XCTFail() }
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(error.localizedDescription, "retry") }
        try await session.update([], final: true) { _ in XCTFail() }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(session.text, "Вторая попытка")
    }

    func testClippedSoundNeedsStrongOverlappingContext() {
        let first = "Сдать чемоданы в багажное отделение и спокойно ы"
        let second = "В багажное отделение и спокойно выпить кофе"
        let merged = TranscriptText.appending(second, to: first, audioOverlap: true, allowClippedEdges: true)
        XCTAssertEqual(merged, "Сдать чемоданы в багажное отделение и спокойно выпить кофе")
        XCTAssertEqual(TranscriptText.appending(second, to: first, audioOverlap: false, allowClippedEdges: true), first + " " + second)
        XCTAssertEqual(TranscriptText.appending("Кофе пить", to: "Кофе и", audioOverlap: true, allowClippedEdges: true),
                       "Кофе и Кофе пить")
    }

    @MainActor func testPauseSeparatesGenuinelyRepeatedWords() async throws {
        var checkpoints: [String] = []
        let session = GigaAMSession(sampleRate: 100) { _, _ in "Повтор." }
        let speech = Array(repeating: Float(1), count: 500)
        try await session.update(speech + Array(repeating: 0, count: 40), final: false) { checkpoints.append($0) }
        try await session.update([1, 1, 1], final: true) { _ in XCTFail() }
        XCTAssertEqual(session.text, "Повтор. Повтор.")
        XCTAssertEqual(checkpoints, ["Повтор."])
    }

    @MainActor func testContinuousSpeechMergesClippedWordsAndDrainsBacklog() async throws {
        var lengths: [Int] = []
        var results = ["Обсудим расписание поездов и куп", "писание поездов и купим билеты на зав", "билеты на завтра."]
        let session = GigaAMSession(sampleRate: 100) { samples, _ in
            lengths.append(samples.count)
            return results.removeFirst()
        }
        var checkpoints: [String] = []
        try await session.update(Array(repeating: 1, count: 2550), final: true) { checkpoints.append($0) }
        XCTAssertEqual(lengths, [1200, 1200, 550])
        XCTAssertEqual(checkpoints.count, 2)
        XCTAssertEqual(session.text, "Обсудим расписание поездов и купим билеты на завтра.")
    }

    @MainActor func testCancelledDecodeCannotPublishOrCheckpoint() async throws {
        let session = GigaAMSession(sampleRate: 100) { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return "Запоздалый результат"
        }
        let task = Task {
            try await session.update(Array(repeating: 1, count: 1200), final: false) { _ in XCTFail() }
        }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(session.text, "")
    }

    @MainActor func testRetryReusesAudioAndKeepsTheNextBatch() async throws {
        var counts: [Int] = []
        let session = GigaAMSession(sampleRate: 100) { samples, _ in
            counts.append(samples.count)
            if counts.count == 1 { throw AppError.message("retry") }
            return samples.count == 1200 ? "Первая фраза" : "Первая фраза и продолжение"
        }
        do {
            try await session.update(Array(repeating: 1, count: 1200), final: false) { _ in XCTFail() }
            XCTFail("Expected a transient error")
        } catch { XCTAssertEqual(error.localizedDescription, "retry") }
        try await session.update([], final: false) { XCTAssertEqual($0, "Первая фраза") }
        try await session.update(Array(repeating: 1, count: 100), final: true) { _ in XCTFail() }
        XCTAssertEqual(counts, [1200, 1200, 300])
        XCTAssertEqual(session.text, "Первая фраза и продолжение")
    }

    func testVeryQuietInputSkipsDecoding() async throws {
        let recognizer = GigaAMRecognizer()
        let quiet = try await recognizer.transcribe(Array(repeating: -0.0001, count: 16_000), sampleRate: 16_000)
        XCTAssertEqual(quiet, "")
    }

    func testMissingModelReportsInstallationProblem() async {
        let recognizer = GigaAMRecognizer(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            try await recognizer.prepare()
            XCTFail("Missing model should prevent recording")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GigaAM v4"))
        }
    }

    private func synthesize(_ phrase: String, voice: String) async throws -> [Float] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", file.path, phrase]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)
        return try await convertedMicrophoneSamples(from: file)
    }

    @MainActor func testBundledModelRecognizesRussianAndEnglish() async throws {
        guard let path = ProcessInfo.processInfo.environment["SHEPOT_GIGAAM_DIR"] else {
            throw XCTSkip("Set SHEPOT_GIGAAM_DIR to a prepared gigaam-v4 directory.")
        }
        let recognizer = GigaAMRecognizer(directory: URL(fileURLWithPath: path))
        try await recognizer.prepare()
        let silence = try await recognizer.transcribe(Array(repeating: 0, count: 48_000), sampleRate: 48_000)
        XCTAssertEqual(silence, "")
        for (voice, phrase, markers) in [
            ("Milena", "Добрый день! Давайте обсудим планы на завтра. Встреча начнётся в десять часов утра.", ["добрый день", "планы", "завтра", "утра"]),
            ("Samantha", "Hello, this is a speech recognition test. The meeting starts tomorrow at ten in the morning.", ["hello", "speech", "tomorrow", "morning"]),
            ("Milena", "Сначала проверим расписание поездов на завтра и выберем удобные места возле окна затем купим билеты и договоримся о встрече возле вокзала чтобы успеть сдать тяжёлые чемоданы в багажное отделение и спокойно выпить кофе перед отправлением поезда а вечером позвоним друзьям и расскажем о нашем путешествии",
             ["сначала", "билеты", "чемоданы", "багажное", "выпить кофе", "друзьям", "путешествии"])
        ] {
            let samples = try await synthesize(phrase, voice: voice)
            let session = GigaAMSession(sampleRate: MicrophonePCMConverter.sampleRate) { samples, rate in
                try await recognizer.transcribe(samples, sampleRate: rate)
            }
            let previewCount = MicrophonePCMConverter.sampleRate * 3
            try await session.update(Array(samples.prefix(previewCount)), final: false) { _ in XCTFail() }
            XCTAssertFalse(session.text.isEmpty)
            try await session.update(Array(samples.dropFirst(previewCount)), final: true) { _ in }
            let text = session.text
            print("\(voice) · \(text)")
            for marker in markers { XCTAssertEqual(text.lowercased().components(separatedBy: marker).count, 2, text) }
        }
        let russian = try await synthesize("Встреча начинается завтра утром.", voice: "Milena")
        let english = try await synthesize("Please send the updated file by Friday.", voice: "Samantha")
        let mixed = GigaAMSession(sampleRate: MicrophonePCMConverter.sampleRate) { samples, rate in
            try await recognizer.transcribe(samples, sampleRate: rate)
        }
        try await mixed.update(russian + english, final: true) { _ in }
        print("Mixed speech · \(mixed.text)")
        for marker in ["завтра", "утром", "file", "friday"] {
            XCTAssertTrue(mixed.text.localizedCaseInsensitiveContains(marker), mixed.text)
        }
    }
}
