import AudioNexusCore
import Foundation

/// Captures microphone audio as ASR-ready PCM frames.
///
/// `events()` has a single-consumer contract; see its documentation. Releasing
/// the service while it is recording stops the engine and finishes the stream.
public actor MicrophoneCaptureService: AudioCapturing {
    public private(set) var state: AudioCaptureState = .idle

    private let platform: any CapturePlatform
    private let eventStream: AsyncStream<AudioCaptureEvent>
    private let eventContinuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let notificationContinuation: AsyncStream<CapturePlatformNotification>.Continuation

    private var engine: (any CaptureEngine)?
    /// Bumped by every start attempt and by `stop()` during `.starting`, so a
    /// start that resumes after its permission await can tell it was cancelled.
    private var startAttempt = 0

    public init() {
        self.init(platform: SystemCapturePlatform())
    }

    init(platform: any CapturePlatform) {
        self.platform = platform

        let events = AsyncStream.makeStream(
            of: AudioCaptureEvent.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        eventStream = events.stream
        eventContinuation = events.continuation

        // Unbounded on purpose: interruption began/ended must never be dropped.
        let notifications = AsyncStream.makeStream(
            of: CapturePlatformNotification.self,
            bufferingPolicy: .unbounded
        )
        notificationContinuation = notifications.continuation

        // One long-lived consumer keeps platform notifications in arrival
        // order. It holds the service weakly so releasing the service ends it.
        let notificationStream = notifications.stream
        Task { [weak self] in
            for await notification in notificationStream {
                await self?.handle(notification)
            }
        }
    }

    isolated deinit {
        engine?.stop()
        platform.deactivateAudioSession()
        notificationContinuation.finish()
        eventContinuation.finish()
    }

    /// Returns the service's one event stream.
    ///
    /// Every call returns the same stream, so there is exactly one consumer;
    /// a second consumer would compete with the first for events. The stream
    /// finishes when the service is released, after the engine, tap and
    /// observers are torn down. It does not finish on `stop()`, so one
    /// consumer can span several start/stop cycles.
    public func events() -> AsyncStream<AudioCaptureEvent> {
        eventStream
    }

    public func start(
        configuration: AudioCaptureConfiguration = .transcription
    ) async throws {
        guard state == .idle else {
            throw AudioCaptureError.invalidState(
                expected: .idle,
                actual: state
            )
        }

        transition(to: .starting)
        startAttempt += 1
        let attempt = startAttempt

        let isPermitted = await platform.requestMicrophonePermission()

        // The actor is reentrant while the permission prompt is up, so
        // `stop()` may have run. It already moved the state to `.idle`.
        guard attempt == startAttempt else {
            throw AudioCaptureError.cancelled
        }

        do {
            guard isPermitted else {
                throw AudioCaptureError.permissionDenied
            }

            try platform.configureAudioSession()
            engine = try platform.startEngine(
                configuration: configuration,
                frames: eventContinuation,
                notifications: notificationContinuation
            )
            transition(to: .recording)
        } catch {
            tearDownEngine()
            platform.deactivateAudioSession()
            transition(to: .idle)

            let captureError = mapToCaptureError(error)
            eventContinuation.yield(.failed(captureError))
            throw captureError
        }
    }

    public func stop() async {
        switch state {
        case .starting:
            // Cancel the pending start. Nothing is running yet, so go straight
            // to idle; the suspended `start` sees the bumped attempt and throws.
            startAttempt += 1
            transition(to: .idle)

        case .recording, .interrupted:
            transition(to: .stopping)
            tearDownEngine()
            platform.deactivateAudioSession()
            transition(to: .idle)

        case .idle, .stopping:
            return
        }
    }

    private func tearDownEngine() {
        engine?.stop()
        engine = nil
    }

    private func transition(to newState: AudioCaptureState) {
        state = newState
        eventContinuation.yield(.stateChanged(newState))
    }

    private func handle(_ notification: CapturePlatformNotification) {
        switch notification {
        case .routeChanged:
            eventContinuation.yield(.routeChanged)

        case .engineConfigurationChanged:
            eventContinuation.yield(.routeChanged)
            handleEngineConfigurationChange()

        case let .interruption(interruption):
            handleInterruption(interruption)
        }
    }

    /// AVAudioEngine stops itself when its configuration changes, for example
    /// when the input device or its format changes. Rebuilding the tap for a
    /// new input format mid-recording would also restart sequence numbers, so
    /// the service ends the session instead and lets the host start again.
    private func handleEngineConfigurationChange() {
        // While interrupted the engine is paused on purpose.
        guard state == .recording, engine?.isRunning == false else {
            return
        }

        tearDownEngine()
        platform.deactivateAudioSession()
        eventContinuation.yield(.failed(.engineStopped))
        transition(to: .idle)
    }

    private func handleInterruption(
        _ interruption: AudioCaptureInterruption
    ) {
        eventContinuation.yield(.interruption(interruption))

        switch interruption {
        case .began:
            guard state == .recording else {
                return
            }

            engine?.pause()
            transition(to: .interrupted)

        case let .ended(shouldResume):
            guard state == .interrupted else {
                return
            }

            guard shouldResume else {
                tearDownEngine()
                platform.deactivateAudioSession()
                transition(to: .idle)
                return
            }

            do {
                try platform.configureAudioSession()
                guard let engine else {
                    throw AudioCaptureError.unavailableInput
                }
                try engine.resume()
                transition(to: .recording)
            } catch {
                let captureError = mapToCaptureError(error)
                eventContinuation.yield(.failed(captureError))
                tearDownEngine()
                platform.deactivateAudioSession()
                transition(to: .idle)
            }
        }
    }

    private func mapToCaptureError(_ error: Error) -> AudioCaptureError {
        if let captureError = error as? AudioCaptureError {
            return captureError
        }

        return .engineStartFailed(error.localizedDescription)
    }
}
