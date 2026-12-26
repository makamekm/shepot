import Accelerate
import Foundation
import SherpaOnnxC

/// Keep the large model warm between dictations. Each decode gets a fresh stream.
/// Both model loading and inference run outside the UI and microphone callbacks.
actor GigaAMRecognizer {
    private let directory: URL
    private var recognizer: OpaquePointer?

    init(directory: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/gigaam-v4")) {
        self.directory = directory
    }

    deinit {
        if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
    }

    func prepare() throws {
        if recognizer != nil { return }
        let model = directory.appendingPathComponent("model.int8.onnx")
        let tokens = directory.appendingPathComponent("tokens.txt")
        guard FileManager.default.isReadableFile(atPath: model.path),
              FileManager.default.isReadableFile(atPath: tokens.path) else {
            throw AppError.message(L("В приложении нет модели GigaAM v4. Переустановите Шёпот или соберите его через scripts/build-app.sh."))
        }
        recognizer = model.path.withCString { modelPath in
            tokens.path.withCString { tokensPath in
                "nemo_ctc".withCString { modelType in
                    var config = SherpaOnnxOfflineRecognizerConfig()
                    config.feat_config.sample_rate = 16_000
                    config.feat_config.feature_dim = 64
                    config.model_config.nemo_ctc.model = modelPath
                    config.model_config.tokens = tokensPath
                    config.model_config.model_type = modelType
                    config.model_config.num_threads = 3
                    return SherpaOnnxCreateOfflineRecognizer(&config)
                }
            }
        }
        guard recognizer != nil else {
            throw AppError.message(L("Не удалось загрузить GigaAM v4. Переустановите Шёпот."))
        }
    }

    func transcribe(_ samples: [Float], sampleRate: Int) throws -> String {
        try Task.checkCancellation()
        guard sampleRate > 0, samples.count <= sampleRate * 30 else {
            throw AppError.message(L("Неподдерживаемый фрагмент аудио для GigaAM v4."))
        }
        // The CTC head can produce letters on digital silence. Skip a window
        // only if even its loudest sample is below -60 dBFS.
        guard samples.count >= sampleRate / 10, vDSP.maximumMagnitude(samples) >= 0.001 else { return "" }
        guard let recognizer, let stream = SherpaOnnxCreateOfflineStream(recognizer) else {
            throw AppError.message(L("Не удалось запустить GigaAM v4."))
        }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        // Sherpa resamples mono Float32 input to the model's 16 kHz.
        SherpaOnnxAcceptWaveformOffline(stream, Int32(sampleRate), samples, Int32(samples.count))
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else {
            throw AppError.message(L("GigaAM v4 не вернула результат распознавания."))
        }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        guard let text = result.pointee.text else { return "" }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
