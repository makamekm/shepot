import AVFoundation
import Accelerate

struct MicrophoneList: Sendable {
    struct Input: Identifiable, Sendable {
        let id: String
        let name: String
    }

    let inputs: [Input]
    let systemID: String?

    static func discover() -> Self {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                         mediaType: .audio, position: .unspecified)
        let available = discovery.devices.filter { $0.isConnected && !$0.isSuspended }
        return Self(inputs: available.map { Input(id: $0.uniqueID, name: $0.localizedName) },
                    systemID: AVCaptureDevice.default(for: .audio)?.uniqueID)
    }

    /// The empty preference follows macOS. Never substitute another input for an explicit choice.
    func selected(_ preference: String) throws -> Input {
        let id = preference.isEmpty ? systemID : preference
        guard let input = inputs.first(where: { $0.id == id }) else {
            throw AppError.message(preference.isEmpty
                ? L("Нет системного микрофона. Подключите микрофон или выберите его в настройках диктовки.")
                : L("Выбранный микрофон недоступен. Подключите его или выберите другой в настройках диктовки."))
        }
        return input
    }
}

protocol AudioCapture: AnyObject {
    func replaceFeed(with next: SpeechAudioFeed)
    func stop()
}

/// One capture per dictation. Serialize hardware changes across quick restarts,
/// keeping blocking AVFoundation operations off both the UI and the sample queue.
final class MicrophoneCapture: NSObject, AudioCapture, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static var interruption: String { L("Микрофон отключён или недоступен. Подключите его или выберите другой в настройках диктовки.") }
    private static let hardware = DispatchQueue(label: "app.shepot.microphone", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []

    private let audio = DispatchQueue(label: "app.shepot.samples", qos: .userInitiated)
    private var accepting = true
    private var lastLevelAt: TimeInterval = 0
    private var lastSampleAt: TimeInterval = 0
    private var feed: SpeechAudioFeed
    private let converter = MicrophonePCMConverter()
    private let onLevel: @MainActor @Sendable (Double) -> Void
    private let onFailure: @MainActor @Sendable (String) -> Void

    init(feed: SpeechAudioFeed, onLevel: @escaping @MainActor @Sendable (Double) -> Void,
         onFailure: @escaping @MainActor @Sendable (String) -> Void) {
        self.feed = feed
        self.onLevel = onLevel
        self.onFailure = onFailure
    }

    func start(deviceID: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.hardware.async { [self] in
                do {
                    try configure(deviceID: deviceID)
                    continuation.resume()
                } catch {
                    tearDown()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func configure(deviceID: String) throws {
        let selection = try MicrophoneList.discover().selected(deviceID)
        guard let device = AVCaptureDevice(uniqueID: selection.id), device.isConnected, !device.isSuspended,
              device.hasMediaType(.audio) else { throw AppError.message(Self.interruption) }
        guard audio.sync(execute: { accepting }) else { throw CancellationError() }
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) }
        catch { throw AppError.message(L("Не удалось открыть микрофон. %@", error.localizedDescription)) }
        let session = AVCaptureSession()
        self.session = session
        guard session.canAddInput(input) else { throw AppError.message(Self.interruption) }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM]
        guard session.canAddOutput(output) else { throw AppError.message(Self.interruption) }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: audio)
        observe(AVCaptureDevice.wasDisconnectedNotification, object: device)
        observe(AVCaptureSession.runtimeErrorNotification, object: session)
        observe(AVCaptureSession.wasInterruptedNotification, object: session)
        guard audio.sync(execute: { accepting }) else { throw CancellationError() }
        session.startRunning()
        guard session.isRunning, device.isConnected, !device.isSuspended else { throw AppError.message(Self.interruption) }
        audio.async { [weak self] in self?.watchForStalledInput() }
    }

    private func observe(_ name: Notification.Name, object: AnyObject) {
        let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            self?.audio.async { [weak self] in self?.interrupt(Self.interruption) }
        }
        observers.append(token)
    }

    private func watchForStalledInput() {
        guard accepting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if lastSampleAt == 0 { lastSampleAt = now }
        // Silent buffers still count. Only a complete halt of the stream is an error.
        if now - lastSampleAt >= 4 { interrupt(Self.interruption); return }
        audio.asyncAfter(deadline: .now() + 2) { [weak self] in self?.watchForStalledInput() }
    }

    private func interrupt(_ message: String) {
        guard accepting else { return }
        accepting = false
        Task { @MainActor [onFailure] in onFailure(message) }
    }

    func replaceFeed(with next: SpeechAudioFeed) {
        audio.sync { feed = next }
    }

    func stop() {
        // Drain callbacks already submitted before the final transcript consumes the feed.
        audio.sync {
            accepting = false
            if let tail = try? converter.finish() { feed.appendOwned(tail) }
        }
        Self.hardware.async { [self] in tearDown() }
    }

    private func tearDown() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        if session?.isRunning == true { session?.stopRunning() }
        session = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard accepting, CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        lastSampleAt = ProcessInfo.processInfo.systemUptime
        let pcm: AVAudioPCMBuffer
        do {
            guard let buffer = try converter.convert(sampleBuffer) else { return }
            pcm = buffer
        } catch { interrupt(error.localizedDescription); return }
        feed.appendOwned(pcm)
        guard let data = pcm.floatChannelData?[0] else { return }
        guard lastSampleAt - lastLevelAt >= 1.0 / 25 else { return }
        lastLevelAt = lastSampleAt
        let rms = vDSP.rootMeanSquare(UnsafeBufferPointer(start: data, count: Int(pcm.frameLength)))
        let level = min(1, max(0, (Double(20 * log10(max(rms, 0.00001))) + 55) / 45))
        Task { @MainActor [onLevel] in onLevel(level) }
    }
}

/// AVCaptureAudioDataOutput can deliver device-native PCM even when asked for
/// a particular rate. Keep a streaming converter across callbacks on the audio queue.
final class MicrophonePCMConverter {
    static let sampleRate = 16_000
    private let target = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)
    private var converter: AVAudioConverter?
    private let unsupported = AppError.message(L("Не удалось обработать звук. Выберите другой микрофон в настройках диктовки."))

    func convert(_ sample: CMSampleBuffer) throws -> AVAudioPCMBuffer? {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, CMSampleBufferDataIsReady(sample),
              let desc = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM, asbd.pointee.mChannelsPerFrame > 0,
              asbd.pointee.mSampleRate > 0, asbd.pointee.mSampleRate.isFinite,
              Double(count) <= 2 * asbd.pointee.mSampleRate, count <= Int(Int32.max),
              let format = AVAudioFormat(streamDescription: asbd), let target,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { throw unsupported }
        pcm.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                          into: pcm.mutableAudioBufferList) == noErr else { throw unsupported }
        if format == target { converter = nil; return pcm }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: target)
            converter?.downmix = true
        }
        guard let converter else { throw unsupported }
        let frames = ceil(Double(count) * target.sampleRate / format.sampleRate)
        return try convert(pcm, using: converter, capacity: AVAudioFrameCount(frames) + 512)
    }

    func finish() throws -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        self.converter = nil
        return try convert(nil, using: converter, capacity: 1024)
    }

    private func convert(_ input: AVAudioPCMBuffer?, using converter: AVAudioConverter,
                         capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard let result = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { throw unsupported }
        var error: NSError?
        // The converter invokes this block synchronously, sometimes more than once.
        final class InputState: @unchecked Sendable { var supplied = false }
        let state = InputState()
        let status = converter.convert(to: result, error: &error) { _, flag in
            guard let input else { flag.pointee = .endOfStream; return nil }
            guard !state.supplied else { flag.pointee = .noDataNow; return nil }
            state.supplied = true
            flag.pointee = .haveData
            return input
        }
        guard status != .error else { throw unsupported }
        return result.frameLength > 0 ? result : nil
    }
}
