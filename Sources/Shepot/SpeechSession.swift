import AVFoundation
import Speech

enum SpeechLanguage: String, CaseIterable {
    case russianEnglish = "ru-RU", german = "de-DE", spanish = "es-ES", french = "fr-FR"

    // Both previous English locales now use the same bilingual model as Russian.
    init(saved: String?) {
        self = saved.flatMap(Self.init(rawValue:)) ?? .russianEnglish
    }

    var title: String {
        switch self {
        case .russianEnglish: return L("Авто · RU/EN")
        case .german: return "Deutsch"
        case .spanish: return "Español"
        case .french: return "Français"
        }
    }

    var usesAppleSpeech: Bool { self != .russianEnglish }
}

enum SpeechWindowPolicy {
    static let duration: TimeInterval = 40
    static let overlap: TimeInterval = 3
    static let finalizationGrace: TimeInterval = 1.2
    static func shouldRotate(bufferedDuration: TimeInterval, requestAge: TimeInterval) -> Bool {
        bufferedDuration >= duration && requestAge >= 1
    }
}

enum TranscriptText {
    private static func key(_ token: Substring) -> String {
        String(token).precomposedStringWithCanonicalMapping.lowercased()
            .trimmingCharacters(in: .punctuationCharacters)
    }
    static func removingPrefix(_ prefix: String, from value: String) -> String? {
        let old = prefix.split(whereSeparator: \.isWhitespace), new = value.split(whereSeparator: \.isWhitespace)
        guard !old.isEmpty, new.count >= old.count,
              zip(old, new).allSatisfy({ key($0.0) == key($0.1) }) else { return nil }
        guard new.count > old.count else { return "" }
        return String(value[new[old.count].startIndex...])
    }
    static func isNewPassage(_ value: String, after previous: String) -> Bool {
        let old = previous.split(whereSeparator: \.isWhitespace)
        let new = value.split(whereSeparator: \.isWhitespace)
        guard old.count >= 6, new.count >= 3 else { return false }
        let oldKeys = Set(old.map(key)), newKeys = Set(new.map(key))
        return oldKeys.intersection(newKeys).count * 100 < min(oldKeys.count, newKeys.count) * 45
    }
    static func appending(_ next: String, to previous: String, audioOverlap: Bool, allowClippedEdges: Bool = false) -> String {
        guard !previous.isEmpty else { return next }
        guard !next.isEmpty else { return previous }
        if audioOverlap {
            let tail = previous.suffix(4096).split(whereSeparator: \.isWhitespace).suffix(32)
            let head = next.split(whereSeparator: \.isWhitespace)
            let old = tail.map(key), new = head.prefix(32).map(key)
            for size in stride(from: min(old.count, new.count), through: 1, by: -1) {
                let end = old.suffix(size), start = new.prefix(size)
                if end.elementsEqual(start) {
                    return head.count == size ? previous : previous + " " + next[head[size].startIndex...]
                }
                // A fixed CTC cut can clip the first word of the new window
                // and the last of the old one. Keep the intact sides.
                if allowClippedEdges, size >= 2,
                   let first = start.first, let last = end.last, !first.isEmpty, !last.isEmpty,
                   let oldFirst = end.first, let newLast = start.last, let clipped = tail.last,
                   oldFirst.hasSuffix(first),
                   end.dropFirst().dropLast().elementsEqual(start.dropFirst().dropLast()) {
                    // A CTC cut can leave only the second sound of a word. Require
                    // several matching words before replacing this very short fragment.
                    let clippedSound = size >= 4 && last.count <= 2 && newLast.count >= 4
                        && newLast.dropFirst().hasPrefix(last)
                    if newLast.hasPrefix(last) || clippedSound {
                        return String(previous[..<clipped.startIndex]) + next[head[size - 1].startIndex...]
                    }
                }
            }
        }
        return previous + " " + next
    }
}

/// Completed windows and detected partial resets never overwrite earlier text.
struct SpeechTranscript {
    private(set) var committed: [String] = []
    private(set) var current = ""
    private var completedText = ""
    private var frozenInRequest: [String] = []
    private var recoveryBaseline = ""
    private var firstAudioTime: TimeInterval?
    private var lastAudioTime: TimeInterval?
    private var audioOverlap = false
    var activeText: String { (frozenInRequest + [current]).filter { !$0.isEmpty }.joined(separator: " ") }
    var text: String { TranscriptText.appending(activeText, to: completedText, audioOverlap: audioOverlap) }

    @discardableResult mutating func accept(_ value: String, audioStart: TimeInterval? = nil, audioEnd: TimeInterval? = nil,
                                           audioTimesReliable: Bool = true) -> Bool {
        var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        var time = audioTimesReliable ? audioStart : nil
        let frozen = frozenInRequest.joined(separator: " ")
        if !frozen.isEmpty, TranscriptText.removingPrefix(value, from: frozen) != nil { return false }
        if let remaining = TranscriptText.removingPrefix(frozen, from: value) {
            guard !remaining.isEmpty else { return false }
            value = remaining; time = nil
        }
        if !recoveryBaseline.isEmpty && value.count < recoveryBaseline.count { return false }
        recoveryBaseline = ""
        let oldWords = current.split(whereSeparator: \.isWhitespace).count
        let newWords = value.split(whereSeparator: \.isWhitespace).count
        let advancedAudio: Bool
        if let time, let firstAudioTime, let lastAudioTime {
            advancedAudio = time > firstAudioTime + 1 && time >= lastAudioTime - 0.05
        } else { advancedAudio = false }
        let shrank = oldWords >= 6 && (value.count < current.count * 3 / 5 || newWords + 3 < oldWords)
        var protectedPrevious = false
        if advancedAudio {
            frozenInRequest.append(current); current = ""; protectedPrevious = true
        } else if shrank || TranscriptText.isNewPassage(value, after: current) {
            // A stale/shorter cumulative hypothesis must not erase the visible draft.
            if TranscriptText.removingPrefix(value, from: current) != nil { return false }
            frozenInRequest.append(current); current = ""; protectedPrevious = true
        }
        current = value
        if let time { firstAudioTime = time }
        if audioTimesReliable, let end = audioEnd, let start = audioStart, end > start + 0.1 { lastAudioTime = end }
        return protectedPrevious
    }
    mutating func prepareRecovery() { recoveryBaseline = current }
    mutating func commit(overlapNext: Bool = false) {
        let full = text
        if !full.isEmpty { committed.append(activeText) }
        completedText = full
        current = ""; frozenInRequest = []; recoveryBaseline = ""; firstAudioTime = nil; lastAudioTime = nil
        audioOverlap = overlapNext
    }
}

/// A bounded RAM-only replay buffer. Microphone capture and the recognizer share this feed.
final class SpeechAudioFeed: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.shepot.speech-feed")
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var buffers: [AVAudioPCMBuffer] = []
    private var duration: TimeInterval = 0
    var bufferedDuration: TimeInterval { queue.sync { duration } }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let copy = Self.copy(buffer) else { return }
        appendOwned(copy)
    }
    /// The producer transfers a unique buffer and must not mutate it after this call.
    func appendOwned(_ copy: AVAudioPCMBuffer) {
        // Recognition/replay must never block the real-time microphone callback.
        queue.async { [self] in
            buffers.append(copy)
            duration += Double(copy.frameLength) / copy.format.sampleRate
            while duration > 60, buffers.count > 1 {
                let first = buffers.removeFirst()
                duration -= Double(first.frameLength) / first.format.sampleRate
            }
            request?.append(copy)
        }
    }
    /// Drain new microphone samples in capture order. Copy outside the queue so
    /// the microphone can keep filling the next batch during GigaAM inference.
    func drainMono() -> [Float] {
        let batch = queue.sync {
            let batch = buffers
            buffers = []
            duration = 0
            return batch
        }
        var samples: [Float] = []
        samples.reserveCapacity(batch.reduce(0) { $0 + Int($1.frameLength) })
        for buffer in batch {
            guard let channel = buffer.floatChannelData?[0] else { continue }
            if buffer.stride == 1 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            } else {
                for i in 0..<Int(buffer.frameLength) { samples.append(channel[i * buffer.stride]) }
            }
        }
        return samples
    }
    func attach(_ request: SFSpeechAudioBufferRecognitionRequest, replay: Bool) {
        queue.sync {
            self.request = request
            if replay { for buffer in buffers { request.append(buffer) } }
            else { buffers.removeAll(keepingCapacity: true); duration = 0 }
        }
    }
    /// End the old request, retaining a short context plus all audio arriving during handover.
    func rotate(retaining seconds: TimeInterval) {
        queue.sync {
            request?.endAudio(); request = nil
            var retained: [AVAudioPCMBuffer] = [], retainedDuration: TimeInterval = 0
            for buffer in buffers.reversed() {
                if retainedDuration >= seconds { break }
                retained.append(buffer)
                retainedDuration += Double(buffer.frameLength) / buffer.format.sampleRate
            }
            buffers = retained.reversed(); duration = retainedDuration
        }
    }
    func detach() { queue.sync { request = nil } }
    func endAudio() { queue.sync { request?.endAudio(); request = nil } }
    func reset() { queue.sync { request = nil; buffers.removeAll(); duration = 0 } }
    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        for (source, destination) in zip(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList), UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)) {
            if let sourceData = source.mData, let destinationData = destination.mData {
                memcpy(destinationData, sourceData, min(Int(source.mDataByteSize), Int(destination.mDataByteSize)))
            }
        }
        return copy
    }
}
