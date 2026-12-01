@testable import AudioNexusParakeet
import AudioNexusTranscription
import Foundation
import Testing

@Test
func segmenterGroupsWordsAtSentencePunctuation() {
    let segments = ParakeetSegmenter.segments(
        from: [
            ParakeetWordTiming(word: "Hello", startTime: 0.0, endTime: 0.2),
            ParakeetWordTiming(word: "world.", startTime: 0.25, endTime: 0.6),
            ParakeetWordTiming(word: "Again", startTime: 0.7, endTime: 1.0),
        ]
    )

    #expect(segments.count == 2)
    #expect(segments[0].text == "Hello world.")
    #expect(segments[0].startTime == .zero)
    #expect(segments[0].endTime == .milliseconds(600))
    #expect(segments[1].text == "Again")
}

@Test
func segmenterGroupsWordsAtLongPauses() {
    let segments = ParakeetSegmenter.segments(
        from: [
            ParakeetWordTiming(word: "First", startTime: 0.0, endTime: 0.2),
            ParakeetWordTiming(word: "thought", startTime: 0.3, endTime: 0.6),
            ParakeetWordTiming(word: "Second", startTime: 1.5, endTime: 1.8),
        ]
    )

    #expect(segments.map(\.text) == ["First thought", "Second"])
}

@Test
func transcriberUsesFixedLanguageAndCanOmitSegments() async throws {
    let transcriber = ParakeetTranscriber(
        engine: StubParakeetEngine(
            behavior: .output(
                ParakeetASROutput(
                    text: "ciao",
                    wordTimings: [
                        ParakeetWordTiming(
                            word: "ciao",
                            startTime: 0.0,
                            endTime: 0.4
                        ),
                    ]
                )
            )
        )
    )
    let audioURL = try makeTemporaryWAV()
    defer { try? FileManager.default.removeItem(at: audioURL) }

    let result = try await transcriber.transcribe(
        TranscriptionRequest(
            audioFileURL: audioURL,
            languageSelection: .fixed(.italian),
            includesSegments: false
        )
    )

    #expect(result.text == "ciao")
    #expect(result.detectedLanguage == .italian)
    #expect(result.segments.isEmpty)
}

@Test
func automaticLanguageReturnsNilWhenParakeetDoesNotDetectLanguage() async throws {
    let transcriber = ParakeetTranscriber(
        engine: StubParakeetEngine(
            behavior: .output(ParakeetASROutput(text: "hello", wordTimings: []))
        )
    )
    let audioURL = try makeTemporaryWAV()
    defer { try? FileManager.default.removeItem(at: audioURL) }

    let result = try await transcriber.transcribe(
        TranscriptionRequest(audioFileURL: audioURL)
    )

    #expect(result.detectedLanguage == nil)
}

@Test
func missingAudioFileThrowsAudioFileNotFound() async throws {
    let transcriber = ParakeetTranscriber(
        engine: StubParakeetEngine(
            behavior: .output(ParakeetASROutput(text: "", wordTimings: []))
        )
    )
    let missingURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("wav")

    await expectTranscriptionError(.audioFileNotFound) {
        _ = try await transcriber.transcribe(
            TranscriptionRequest(audioFileURL: missingURL)
        )
    }
}

@Test
func missingModelDirectoryThrowsModelUnavailable() async throws {
    let modelsURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent(ParakeetModel.directoryName, isDirectory: true)

    await expectTranscriptionErrorMatching {
        if case .modelUnavailable = $0 { return true }
        return false
    } operation: {
        _ = try await ParakeetTranscriber(modelsDirectoryURL: modelsURL)
    }
}

@Test
func wronglyNamedModelDirectoryThrowsModelUnavailable() async throws {
    let modelsURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("parakeet-renamed", isDirectory: true)

    await expectTranscriptionErrorMatching {
        if case let .modelUnavailable(message) = $0 {
            return message.contains(ParakeetModel.directoryName)
        }
        return false
    } operation: {
        _ = try await ParakeetTranscriber(modelsDirectoryURL: modelsURL)
    }
}

@Test
func pinnedDescriptorMatchesFluidAudioLayout() throws {
    let descriptor = try ParakeetModel.tdtV3Descriptor()

    #expect(ParakeetModel.directoryName == "parakeet-tdt-0.6b-v3")
    #expect(descriptor.fileName == ParakeetModel.directoryName)
    #expect(descriptor.storage == .directory)
    #expect(descriptor.sha256 == ParakeetModel.tdtV3TreeSHA256)
    #expect(descriptor.expectedByteCount == ParakeetModel.tdtV3ByteCount)
}

@Test
func segmentTimesAreRoundedToMilliseconds() {
    let segments = ParakeetSegmenter.segments(
        from: [
            ParakeetWordTiming(word: "Hi.", startTime: 4.5600000000000005, endTime: 4.9),
        ]
    )

    #expect(segments.first?.startTime == .milliseconds(4560))
    #expect(segments.first?.endTime == .milliseconds(4900))
}

@Test
func engineErrorsAreMappedToTranscriptionErrors() async throws {
    let transcriber = ParakeetTranscriber(
        engine: StubParakeetEngine(
            behavior: .error(.modelUnavailable("missing models"))
        )
    )
    let audioURL = try makeTemporaryWAV()
    defer { try? FileManager.default.removeItem(at: audioURL) }

    await expectTranscriptionError(.modelUnavailable("missing models")) {
        _ = try await transcriber.transcribe(
            TranscriptionRequest(audioFileURL: audioURL)
        )
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PARAKEET_MODELS_DIR"] != nil))
func transcribesGeneratedClipWhenModelsAreProvided() async throws {
    guard let modelsPath = ProcessInfo.processInfo.environment["PARAKEET_MODELS_DIR"] else {
        return
    }

    let audioURL = try makeSpokenWAV("Good morning everyone. Let's review the plan.")
    defer { try? FileManager.default.removeItem(at: audioURL) }

    let transcriber = try await ParakeetTranscriber(
        modelsDirectoryURL: URL(fileURLWithPath: modelsPath, isDirectory: true)
    )
    let result = try await transcriber.transcribe(
        TranscriptionRequest(audioFileURL: audioURL)
    )

    #expect(result.detectedLanguage == nil)
    #expect(result.text.lowercased().contains("good morning"))
    #expect(!result.segments.isEmpty)
}

/// Speaks `text` with macOS `say`, then converts it to 16 kHz mono PCM WAV.
private func makeSpokenWAV(_ text: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    let aiff = base.appendingPathExtension("aiff")
    let wav = base.appendingPathExtension("wav")
    try run("/usr/bin/say", ["-o", aiff.path, text])
    try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path])
    try? FileManager.default.removeItem(at: aiff)
    return wav
}

private func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw TranscriptionError.engineFailure("\(tool) exited with \(process.terminationStatus)")
    }
}

private enum StubBehavior: Sendable {
    case output(ParakeetASROutput)
    case error(TranscriptionError)
}

private struct StubParakeetEngine: ParakeetASREngine {
    let behavior: StubBehavior

    func transcribe(
        _ audioFileURL: URL,
        language: TranscriptionLanguage?
    ) async throws -> ParakeetASROutput {
        switch behavior {
        case let .output(output):
            return output
        case let .error(error):
            throw error
        }
    }
}

private func expectTranscriptionError(
    _ expected: TranscriptionError,
    operation: () async throws -> Void
) async {
    await expectTranscriptionErrorMatching({ $0 == expected }, operation: operation)
}

private func expectTranscriptionErrorMatching(
    _ matches: (TranscriptionError) -> Bool,
    operation: () async throws -> Void
) async {
    do {
        try await operation()
        Issue.record("Expected a TranscriptionError.")
    } catch let error as TranscriptionError {
        #expect(matches(error))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private func makeTemporaryWAV(duration: Double = 0.4) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("wav")
    try makeSineWaveWAV(duration: duration).write(to: url)
    return url
}

private func makeSineWaveWAV(duration: Double) -> Data {
    let sampleRate = 16_000
    let frameCount = max(1, Int(duration * Double(sampleRate)))
    var pcm = Data()
    pcm.reserveCapacity(frameCount * 2)

    for frame in 0..<frameCount {
        let phase = 2.0 * Double.pi * 440.0 * Double(frame) / Double(sampleRate)
        let sample = Int16(Double(Int16.max) * 0.1 * sin(phase))
        var littleEndian = sample.littleEndian
        withUnsafeBytes(of: &littleEndian) { pcm.append(contentsOf: $0) }
    }

    var data = Data()
    data.append("RIFF".data(using: .ascii)!)
    data.append(UInt32(36 + pcm.count).littleEndianData)
    data.append("WAVEfmt ".data(using: .ascii)!)
    data.append(UInt32(16).littleEndianData)
    data.append(UInt16(1).littleEndianData)
    data.append(UInt16(1).littleEndianData)
    data.append(UInt32(sampleRate).littleEndianData)
    data.append(UInt32(sampleRate * 2).littleEndianData)
    data.append(UInt16(2).littleEndianData)
    data.append(UInt16(16).littleEndianData)
    data.append("data".data(using: .ascii)!)
    data.append(UInt32(pcm.count).littleEndianData)
    data.append(pcm)
    return data
}

private extension FixedWidthInteger {
    var littleEndianData: Data {
        var value = littleEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}
