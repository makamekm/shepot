import AVFoundation
import Speech
import Combine

@MainActor
protocol SpeechSegment: AnyObject {
    var feed: SpeechAudioFeed { get }
    var recognitionLabel: String { get }
    var failureMessage: String { get }
    var onText: ((String) -> Void)? { get set }
    var onStatus: ((String) -> Void)? { get set }
    var onCheckpoint: ((String) -> Void)? { get set }
    func prepare() async throws
    func start()
    func finish() async throws -> String
    func cancel()
}

/// One microphone and one transcript for the entire dictation. Each language
/// gets a separate feed so that Apple Speech never replays a local segment.
@MainActor
final class SpeechRecorder: ObservableObject {
    @Published var transcript = ""
    @Published var level: Double = 0
    @Published var status = ""
    @Published private(set) var switching = false
    var onCheckpoint: ((String) -> Void)?
    var onInterruption: ((String) -> Void)?
    private let gigaAM = GigaAMRecognizer()
    private var capture: AudioCapture?
    private var segment: SpeechSegment?
    private var completed = ""
    private var sessionID = UUID()
    private var makeSegment: ((SpeechLanguage) throws -> SpeechSegment)?
    private var transition: Task<Void, Never>?
    private var statusReset: Task<Void, Never>?
    private var draining = false
    private var transitionError: Error?

    var recognitionLabel: String { segment?.recognitionLabel ?? L("GigaAM v4 · На устройстве") }
    var failureMessage: String { segment?.failureMessage ?? L("Не удалось разобрать речь.") }

    static var microphoneGranted: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var speechGranted: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }
    static func authorize(for language: SpeechLanguage) async throws {
        if !microphoneGranted {
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            guard mic else { throw AppError.message(L("Разрешите микрофон в Системных настройках → Конфиденциальность и безопасность → Микрофон.")) }
        }
        try Task.checkCancellation()
        if language.usesAppleSpeech && !speechGranted {
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard status == .authorized else { throw AppError.message(L("Разрешите распознавание речи в настройках macOS.")) }
        }
        try Task.checkCancellation()
    }

    func prewarm() {
        Task.detached(priority: .utility) { [gigaAM] in try? await gigaAM.prepare() }
    }

    func start(language: SpeechLanguage, offlineOnly: Bool, hints: [String], microphoneID: String) async throws {
        cancel()
        let id = sessionID
        let first = try RecognitionSegment(language: language, offlineOnly: offlineOnly, hints: hints, gigaAM: gigaAM)
        let input = MicrophoneCapture(feed: first.feed, onLevel: { [weak self] value in
            guard let self, self.sessionID == id, self.capture != nil else { return }
            self.level = value
        }, onFailure: { [weak self] reason in
            guard let self, self.sessionID == id, self.capture != nil else { return }
            self.onInterruption?(reason)
        })
        do {
            capture = input
            try await input.start(deviceID: microphoneID)
            try await first.prepare()
            try Task.checkCancellation()
            guard sessionID == id else { throw CancellationError() }
            begin(first, input: input) { [gigaAM] language in
                try RecognitionSegment(language: language, offlineOnly: offlineOnly, hints: hints, gigaAM: gigaAM)
            }
        } catch {
            if sessionID == id { cancel() }
            throw error
        }
    }

    func begin(_ first: SpeechSegment, input: AudioCapture,
               makeSegment: @escaping (SpeechLanguage) throws -> SpeechSegment) {
        capture = input
        self.makeSegment = makeSegment
        completed = ""
        transcript = ""
        status = ""
        activate(first)
    }

    private func combined(_ text: String) -> String {
        [completed, text.trimmingCharacters(in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func activate(_ next: SpeechSegment) {
        segment = next
        next.onText = { [weak self] text in
            guard let self else { return }
            self.transcript = self.combined(text)
        }
        next.onStatus = { [weak self] message in
            guard let self, self.statusReset == nil else { return }
            self.status = message
        }
        next.onCheckpoint = { [weak self] text in
            guard let self else { return }
            self.onCheckpoint?(self.combined(text))
        }
        next.start()
    }

    func select(_ language: SpeechLanguage,
                authorize: @escaping (SpeechLanguage) async throws -> Void = SpeechRecorder.authorize,
                onSelected: @escaping () -> Void) {
        guard !switching, let previous = segment, let input = capture, let makeSegment else { return }
        let id = sessionID
        statusReset?.cancel()
        statusReset = nil
        switching = true
        status = ""
        transition = Task { @MainActor in
            defer {
                if sessionID == id {
                    switching = false
                    draining = false
                    transition = nil
                }
            }
            do {
                try await authorize(language)
                try Task.checkCancellation()
                let next = try makeSegment(language)
                try await next.prepare()
                try Task.checkCancellation()
                guard sessionID == id, capture != nil else { return }
                // From this sample boundary onward, buffer only for the next language.
                draining = true
                input.replaceFeed(with: next.feed)
                onSelected()
                let final = try await previous.finish()
                guard sessionID == id, !Task.isCancelled else { return }
                completed = combined(final)
                transcript = completed
                if !completed.isEmpty { onCheckpoint?(completed) }
                deactivate()
                status = ""
                activate(next)
            } catch {
                guard sessionID == id, !Task.isCancelled else { return }
                if draining {
                    transitionError = error
                    onInterruption?(error.localizedDescription)
                } else {
                    // Permission or availability failure leaves the old feed intact.
                    status = error.localizedDescription
                    statusReset = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        self?.status = ""
                        self?.statusReset = nil
                    }
                }
            }
        }
    }

    func finish() async throws -> String {
        let id = sessionID
        stopCapture()
        if draining {
            await transition?.value
        } else {
            // Never delay Stop waiting for the user to answer a permission prompt.
            transition?.cancel()
        }
        guard sessionID == id, !Task.isCancelled else { throw CancellationError() }
        if let transitionError { throw transitionError }
        guard let segment else { return transcript }
        let text = try await segment.finish()
        guard sessionID == id, !Task.isCancelled else { throw CancellationError() }
        transcript = combined(text)
        return transcript
    }

    func cancel() {
        sessionID = UUID()
        transition?.cancel()
        transition = nil
        statusReset?.cancel()
        statusReset = nil
        transitionError = nil
        switching = false
        draining = false
        stopCapture()
        deactivate()
        makeSegment = nil
        completed = ""
    }

    private func deactivate() {
        segment?.onCheckpoint = nil
        segment?.onText = nil
        segment?.onStatus = nil
        segment?.cancel()
        segment = nil
    }

    private func stopCapture() {
        capture?.stop()
        capture = nil
        level = 0
    }
}
