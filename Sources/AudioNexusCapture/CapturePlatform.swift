import Foundation

/// A platform signal that the capture service reacts to on its actor.
///
/// Observers push these into one `AsyncStream`, which a single task drains in
/// order. Hopping through separate unstructured `Task`s could reorder them.
enum CapturePlatformNotification: Equatable, Sendable {
    case engineConfigurationChanged
    case routeChanged
    case interruption(AudioCaptureInterruption)
}

/// A started capture engine. It is owned and called only by the capture actor.
protocol CaptureEngine: AnyObject {
    var isRunning: Bool { get }

    /// Pauses the engine but keeps the tap installed, for interruptions.
    func pause()

    /// Starts a paused engine again.
    func resume() throws

    /// Removes observers and the tap, then stops the engine. Idempotent.
    func stop()
}

/// The hardware-facing seam of `MicrophoneCaptureService`.
///
/// The production implementation talks to `AVAudioEngine`; tests substitute a
/// fake so the state machine can run without a microphone.
protocol CapturePlatform: Sendable {
    func requestMicrophonePermission() async -> Bool
    func configureAudioSession() throws
    func deactivateAudioSession()

    /// Builds, wires and starts an engine. Converted frames go to `frames`;
    /// platform signals go to `notifications`.
    func startEngine(
        configuration: AudioCaptureConfiguration,
        frames: AsyncStream<AudioCaptureEvent>.Continuation,
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) throws -> any CaptureEngine
}
