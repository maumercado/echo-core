import AudioNexusCore
import Foundation

public struct RecordedAudioFile: Equatable, Sendable {
    public let url: URL
    public let format: AudioPCMFormat
    public let frameCount: UInt64
    /// `AudioFrame` chunks (by sequence number, not samples) that never
    /// reached the writer. Non-zero means the audio has gaps: it is shorter
    /// than the real recording, with no silence inserted.
    public let droppedFrameCount: UInt64
    /// Number of separate gaps in the sequence.
    public let gapCount: UInt64

    init(
        url: URL,
        format: AudioPCMFormat,
        frameCount: UInt64,
        droppedFrameCount: UInt64 = 0,
        gapCount: UInt64 = 0
    ) {
        self.url = url
        self.format = format
        self.frameCount = frameCount
        self.droppedFrameCount = droppedFrameCount
        self.gapCount = gapCount
    }

    public var hasGaps: Bool {
        gapCount > 0
    }

    public var duration: Duration {
        .seconds(Double(frameCount) / Double(format.sampleRate))
    }
}

public enum AudioRecordingWriterState: Equatable, Sendable {
    case writing
    case finalized
    case discarded
}

public enum AudioRecordingError: Error, Equatable, Sendable {
    case storageUnavailable(String)
    case invalidState(
        expected: AudioRecordingWriterState,
        actual: AudioRecordingWriterState
    )
    case mismatchedFormat
    case unsupportedFormat
    case fileTooLarge
    case recordingOutsideStore
    case fileOperationFailed(String)
}
