import Accelerate
import Foundation

/// The CTC model decodes a whole utterance. Refresh the draft for the current
/// window, committing it at a pause or with a short overlap in continuous speech.
@MainActor
final class GigaAMSession {
    typealias Decode = ([Float], Int) async throws -> String
    private let decode: Decode
    private let sampleRate: Int
    private var samples: [Float] = []
    private var committed = ""
    private var draft = ""
    private var overlap = 0
    private var previewCurrent = false

    init(sampleRate: Int, decode: @escaping Decode) {
        self.sampleRate = sampleRate
        self.decode = decode
    }

    var text: String {
        TranscriptText.appending(draft, to: committed, audioOverlap: overlap > 0, allowClippedEdges: true)
    }

    func update(_ audio: [Float], final: Bool, checkpoint: (String) -> Void) async throws {
        // An in-flight preview can finish after the microphone has already stopped.
        // Reuse it if there was no new sound after an established silent tail.
        if previewCurrent, !audio.isEmpty {
            let tail = sampleRate / 4
            previewCurrent = tail > 0 && samples.count >= tail
                && vDSP.maximumMagnitude(samples.suffix(tail)) < 0.001
                && vDSP.maximumMagnitude(audio) < 0.001
        }
        samples.append(contentsOf: audio)
        while samples.count > overlap {
            try Task.checkCancellation()
            let boundary = windowBoundary()
            if boundary == nil, previewCurrent { break }
            previewCurrent = false
            let count = boundary?.end ?? samples.count
            let chunk = count == samples.count ? samples : Array(samples.prefix(count))
            let value = try await decode(chunk, sampleRate)
            try Task.checkCancellation()
            if !value.isEmpty { draft = value }
            guard let boundary else { previewCurrent = true; break }
            let full = text
            if !draft.isEmpty { checkpoint(full) }
            committed = full
            draft = ""
            overlap = boundary.overlap
            samples.removeFirst(count - overlap)
            // While recording, leave a small tail for the next preview.
            if !final, samples.count - overlap < sampleRate / 2 { break }
        }
        if final { samples.removeAll() }
    }

    private func windowBoundary() -> (end: Int, overlap: Int)? {
        let limit = sampleRate * 12
        guard samples.count >= 5 * sampleRate else { return nil }
        // Split in a pause of at least 400 ms. Look only within the model window
        // even if microphone buffers accumulated during a slow decode.
        let frame = sampleRate / 10
        let end = min(limit, samples.count)
        var quiet = 0
        for start in stride(from: 5 * sampleRate - frame * 4, through: end - frame, by: frame) {
            let rms = vDSP.rootMeanSquare(samples[start..<(start + frame)])
            quiet = rms < 0.003 ? quiet + 1 : 0
            if quiet == 4 { return (start - frame, 0) }
        }
        return end == limit ? (limit, sampleRate * 2) : nil
    }
}
