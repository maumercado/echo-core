import AudioNexusTranscription
import FluidAudio
import Foundation

public actor ParakeetTranscriber: SpeechTranscribing {
    private let engine: any ParakeetASREngine

    public init(modelsDirectoryURL: URL) async throws {
        ModelHub.offlineMode = true

        guard modelsDirectoryURL.lastPathComponent == ParakeetModel.directoryName else {
            throw TranscriptionError.modelUnavailable(
                "Parakeet models must be in a folder named \(ParakeetModel.directoryName); got \(modelsDirectoryURL.lastPathComponent)."
            )
        }

        guard AsrModels.modelsExist(
            at: modelsDirectoryURL,
            version: .v3,
            encoderPrecision: .int8
        ) else {
            throw TranscriptionError.modelUnavailable(
                "Parakeet TDT v3 models are not installed at \(modelsDirectoryURL.path)."
            )
        }

        do {
            let models = try await AsrModels.load(
                from: modelsDirectoryURL,
                version: .v3,
                encoderPrecision: .int8
            )
            engine = FluidParakeetASREngine(models: models)
        } catch {
            throw ParakeetErrorMapper.map(error)
        }
    }

    init(engine: any ParakeetASREngine) {
        self.engine = engine
    }

    public func transcribe(
        _ request: TranscriptionRequest
    ) async throws -> TranscriptionResult {
        guard FileManager.default.fileExists(atPath: request.audioFileURL.path) else {
            throw TranscriptionError.audioFileNotFound
        }

        let language = request.languageSelection.fixedLanguage

        do {
            let output = try await engine.transcribe(
                request.audioFileURL,
                language: language
            )
            return TranscriptionResult(
                text: output.text,
                detectedLanguage: language,
                segments: request.includesSegments
                    ? ParakeetSegmenter.segments(from: output.wordTimings)
                    : []
            )
        } catch {
            throw ParakeetErrorMapper.map(error)
        }
    }
}

protocol ParakeetASREngine: Sendable {
    func transcribe(
        _ audioFileURL: URL,
        language: TranscriptionLanguage?
    ) async throws -> ParakeetASROutput
}

struct ParakeetASROutput: Equatable, Sendable {
    let text: String
    let wordTimings: [ParakeetWordTiming]
}

struct ParakeetWordTiming: Equatable, Sendable {
    let word: String
    let startTime: TimeInterval
    let endTime: TimeInterval
}

private actor FluidParakeetASREngine: ParakeetASREngine {
    private let manager: AsrManager

    init(models: AsrModels) {
        manager = AsrManager(config: .default, models: models)
    }

    func transcribe(
        _ audioFileURL: URL,
        language: TranscriptionLanguage?
    ) async throws -> ParakeetASROutput {
        var decoderState = try TdtDecoderState(
            decoderLayers: await manager.decoderLayerCount
        )
        let result = try await manager.transcribe(
            audioFileURL,
            decoderState: &decoderState,
            language: language?.fluidLanguage
        )
        let wordTimings = buildWordTimings(
            from: result.tokenTimings ?? []
        ).map {
            ParakeetWordTiming(
                word: $0.word,
                startTime: $0.startTime,
                endTime: $0.endTime
            )
        }
        return ParakeetASROutput(text: result.text, wordTimings: wordTimings)
    }
}

/// Rounds engine timings to whole milliseconds, avoiding values such as
/// 4.5600000000000005 s from floating-point frame math.
private func milliseconds(_ seconds: TimeInterval) -> Duration {
    .milliseconds(Int((max(seconds, 0) * 1000).rounded()))
}

enum ParakeetSegmenter {
    private static let maximumSegmentDuration: TimeInterval = 12
    private static let sentenceGap: TimeInterval = 0.8
    private static let terminalPunctuation = CharacterSet(charactersIn: ".!?")

    static func segments(
        from words: [ParakeetWordTiming]
    ) -> [TranscriptionSegment] {
        var segments: [TranscriptionSegment] = []
        var currentWords: [ParakeetWordTiming] = []

        func flush() {
            guard
                let first = currentWords.first,
                let last = currentWords.last
            else { return }

            segments.append(
                TranscriptionSegment(
                    text: currentWords.map(\.word).joined(separator: " "),
                    startTime: milliseconds(first.startTime),
                    endTime: milliseconds(max(last.endTime, first.startTime))
                )
            )
            currentWords.removeAll(keepingCapacity: true)
        }

        for word in words where !word.word.isEmpty {
            let previous = currentWords.last
            let shouldStartNewSegment =
                previous.map { word.startTime - $0.endTime >= sentenceGap } == true
                || currentWords.first.map {
                    word.endTime - $0.startTime > maximumSegmentDuration
                } == true

            if shouldStartNewSegment {
                flush()
            }

            currentWords.append(word)

            if word.word.rangeOfCharacter(from: terminalPunctuation) != nil {
                flush()
            }
        }

        flush()
        return segments
    }
}

enum ParakeetErrorMapper {
    static func map(_ error: Error) -> TranscriptionError {
        if let transcriptionError = error as? TranscriptionError {
            return transcriptionError
        }

        if let asrError = error as? ASRError {
            switch asrError {
            case .notInitialized,
                .modelLoadFailed,
                .modelCompilationFailed,
                .unsupportedPlatform,
                .encoderInstantiationFailed:
                return .modelUnavailable(asrError.localizedDescription)
            case .fileAccessFailed:
                return .audioFileNotFound
            case .invalidAudioData,
                .processingFailed,
                .streamingConversionFailed:
                return .engineFailure(asrError.localizedDescription)
            }
        }

        if let downloadError = error as? DownloadError {
            switch downloadError {
            case .modelMissing,
                .networkDisabled,
                .modelNotFound:
                return .modelUnavailable(downloadError.localizedDescription)
            case .invalidResponse,
                .rateLimited,
                .downloadFailed,
                .htmlErrorResponse,
                .invalidArtifact,
                .stalled:
                return .engineFailure(downloadError.localizedDescription)
            }
        }

        if let modelError = error as? AsrModelsError {
            return .modelUnavailable(modelError.localizedDescription)
        }

        return .engineFailure(error.localizedDescription)
    }
}

private extension TranscriptionLanguageSelection {
    var fixedLanguage: TranscriptionLanguage? {
        guard case let .fixed(language) = self else { return nil }
        return language
    }
}

private extension TranscriptionLanguage {
    var fluidLanguage: Language {
        switch self {
        case .english:
            return .english
        case .spanish:
            return .spanish
        case .italian:
            return .italian
        }
    }
}
