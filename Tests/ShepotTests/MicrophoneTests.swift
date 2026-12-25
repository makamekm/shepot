import AVFoundation
import XCTest
@testable import Shepot

final class MicrophoneTests: XCTestCase {
    private let builtIn = MicrophoneList.Input(id: "builtin", name: "Mac")
    private let external = MicrophoneList.Input(id: "usb", name: "USB")

    func testMissingInputAndSystemDeviceChanges() throws {
        XCTAssertThrowsError(try MicrophoneList(inputs: [], systemID: nil).selected(""))
        let noDefault = MicrophoneList(inputs: [external], systemID: nil)
        XCTAssertThrowsError(try noDefault.selected(""))
        XCTAssertEqual(try noDefault.selected("usb").name, "USB")
        let devices = MicrophoneList(inputs: [builtIn, external], systemID: "usb")
        XCTAssertEqual(try devices.selected("").id, "usb")
        XCTAssertEqual(try devices.selected("builtin").id, "builtin")
        let changed = MicrophoneList(inputs: [builtIn, external], systemID: "builtin")
        XCTAssertEqual(try changed.selected("").id, "builtin")
        XCTAssertEqual(try changed.selected("usb").id, "usb")
    }

    @MainActor func testPreferenceSurvivesUnplugAndReconnectWithoutSwitchingMicrophones() throws {
        let domain = "shepot-input-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.microphoneID, "")
        settings.microphoneID = external.id
        let restored = AppSettings(defaults: defaults)
        let disconnected = MicrophoneList(inputs: [builtIn], systemID: builtIn.id)
        XCTAssertThrowsError(try disconnected.selected(restored.microphoneID))
        let connected = MicrophoneList(inputs: [builtIn, external], systemID: builtIn.id)
        XCTAssertEqual(try connected.selected(restored.microphoneID).id, external.id)
        restored.microphoneID = ""
        XCTAssertEqual(try connected.selected(AppSettings(defaults: defaults).microphoneID).id, builtIn.id)
    }

    @MainActor func testMissingDeviceCanBeRetriedWithoutOpeningAMicrophone() async {
        let recorder = SpeechRecorder()
        for _ in 0..<3 {
            do {
                try await recorder.start(language: .russianEnglish, offlineOnly: true, hints: [],
                                         microphoneID: "nonexistent-\(UUID().uuidString)")
                XCTFail("Should reject an absent device even when a default exists")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("микрофон недоступен"), error.localizedDescription)
            }
            recorder.cancel()
            XCTAssertEqual(recorder.level, 0)
            XCTAssertTrue(recorder.transcript.isEmpty)
        }
    }

    @MainActor func testInterruptedRecordingKeepsDraftWithoutEditingOrInsertion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "shepot-input-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: defaults)
        settings.codexPath = directory.appendingPathComponent("no-network").path
        let app = AppModel(history: HistoryStore(directory: directory), settings: settings)
        app.phase = .recording
        app.recorder.transcript = "Часть диктовки"
        app.recorder.onInterruption?(MicrophoneCapture.interruption)
        app.recorder.onInterruption?("Повторное уведомление")
        for _ in 0..<100 where app.phase == .processing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(app.phase, .error)
        XCTAssertEqual(app.message, MicrophoneCapture.interruption)
        XCTAssertEqual(app.processingStep, .speech)
        XCTAssertEqual(app.lastText, "Часть диктовки.")
        XCTAssertEqual(app.history.entries.count, 1)
        XCTAssertEqual(app.history.entries.first?.text, app.lastText)
        XCTAssertFalse(app.isBusy)
    }

    func testCaptureFormatWithSyntheticStereoAudio() async throws {
        // Use the real AVFoundation PCM conversion with a generated file, never the user's mic.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        for channel in 0..<2 {
            for frame in 0..<48_000 {
                buffer.floatChannelData![channel][frame] = sin(2 * Float.pi * 440 * Float(frame) / 48_000) * 0.25
            }
        }
        var fileSettings = format.settings
        fileSettings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: fileSettings).write(from: buffer)
        let mono = try await convertedMicrophoneSamples(from: url)
        XCTAssertEqual(mono.count, 16_000, accuracy: 10)
        XCTAssertEqual(try XCTUnwrap(mono.max()), 0.25, accuracy: 0.02)
    }
}

/// Reproduce the capture callback format without requesting access to a physical device.
func convertedMicrophoneSamples(from url: URL) async throws -> [Float] {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: asset)
    let track = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
    reader.add(track)
    XCTAssertTrue(reader.startReading())
    let feed = SpeechAudioFeed()
    let converter = MicrophonePCMConverter()
    while let sample = track.copyNextSampleBuffer() {
        if CMSampleBufferGetNumSamples(sample) == 0 { continue }
        guard let pcm = try converter.convert(sample) else { continue }
        XCTAssertEqual(pcm.format.sampleRate, 16_000)
        XCTAssertEqual(pcm.format.channelCount, 1)
        feed.appendOwned(pcm)
    }
    if let tail = try converter.finish() { feed.appendOwned(tail) }
    XCTAssertEqual(reader.status, .completed)
    return feed.drainMono()
}
