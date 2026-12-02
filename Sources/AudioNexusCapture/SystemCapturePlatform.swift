import AudioNexusCore
import AVFoundation
import Foundation

/// The production `CapturePlatform`: system permission, `AVAudioSession` and
/// an `AVAudioEngine` input tap.
struct SystemCapturePlatform: CapturePlatform {
    func requestMicrophonePermission() async -> Bool {
        #if os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
        #elseif os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied:
            return false
        @unknown default:
            return false
        }
        #endif
    }

    func configureAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .record,
            mode: .measurement,
            options: [.allowBluetoothHFP]
        )
        try session.setActive(true)
        #endif
    }

    func deactivateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: [.notifyOthersOnDeactivation]
        )
        #endif
    }

    func startEngine(
        configuration: AudioCaptureConfiguration,
        frames: AsyncStream<AudioCaptureEvent>.Continuation,
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) throws -> any CaptureEngine {
        try MicrophoneEngine(
            configuration: configuration,
            frames: frames,
            notifications: notifications
        )
    }
}

/// Owns one `AVAudioEngine`, its input tap and its notification observers.
///
/// Only the capture actor calls into it, and the tap and observer closures
/// capture continuations rather than the engine, so the unchecked conformance
/// holds. Releasing the service therefore never leaves a closure keeping the
/// engine alive.
private final class MicrophoneEngine: CaptureEngine, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var hasInstalledTap = false
    private var observerTokens: [NSObjectProtocol] = []

    var isRunning: Bool { engine.isRunning }

    init(
        configuration: AudioCaptureConfiguration,
        frames: AsyncStream<AudioCaptureEvent>.Continuation,
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) throws {
        do {
            try configure(
                configuration: configuration,
                frames: frames,
                notifications: notifications
            )
        } catch {
            stop()
            throw error
        }
    }

    func pause() {
        engine.pause()
    }

    func resume() throws {
        try engine.start()
    }

    func stop() {
        let notificationCenter = NotificationCenter.default
        observerTokens.forEach(notificationCenter.removeObserver)
        observerTokens.removeAll()

        if hasInstalledTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInstalledTap = false
        }

        engine.stop()
    }

    private func configure(
        configuration: AudioCaptureConfiguration,
        frames: AsyncStream<AudioCaptureEvent>.Continuation,
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard
            inputFormat.channelCount > 0,
            inputFormat.sampleRate > 0
        else {
            throw AudioCaptureError.unavailableInput
        }

        let processor = try AudioBufferProcessor(
            inputFormat: inputFormat,
            outputFormat: configuration.outputFormat
        )

        try installTap(
            on: inputNode,
            bufferSize: Self.bufferSize(
                duration: configuration.bufferDuration,
                sampleRate: inputFormat.sampleRate
            ),
            format: inputFormat
        ) { buffer, _ in
            do {
                frames.yield(.frame(try processor.process(buffer)))
            } catch let error as AudioCaptureError {
                frames.yield(.failed(error))
            } catch {
                frames.yield(
                    .failed(.conversionFailed(error.localizedDescription))
                )
            }
        }
        hasInstalledTap = true

        engine.prepare()

        do {
            try engine.start()
        } catch {
            throw AudioCaptureError.engineStartFailed(
                error.localizedDescription
            )
        }

        installObservers(notifications: notifications)
    }

    /// Wraps the macOS 27 replacement for the deprecated
    /// `installTap(onBus:bufferSize:format:block:)`.
    ///
    /// The SDK marks `installTapOnBus:bufferSize:format:error:block:` as
    /// `NS_REFINED_FOR_SWIFT` but ships no Swift refinement. The importer
    /// exposes it as a throwing `__installTap` whose `error:` parameter has
    /// type `()`, so callers pass `()` and catch the thrown error.
    private func installTap(
        on node: AVAudioNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping AVAudioNodeTapBlock
    ) throws {
        do {
            try node.__installTap(
                onBus: 0,
                bufferSize: bufferSize,
                format: format,
                error: (),
                block: block
            )
        } catch {
            throw AudioCaptureError.engineStartFailed(
                error.localizedDescription
            )
        }
    }

    private func installObservers(
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) {
        let notificationCenter = NotificationCenter.default

        observerTokens.append(
            notificationCenter.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                notifications.yield(.engineConfigurationChanged)
            }
        )

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()

        observerTokens.append(
            notificationCenter.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: session,
                queue: nil
            ) { _ in
                notifications.yield(.routeChanged)
            }
        )

        observerTokens.append(
            notificationCenter.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: nil
            ) { notification in
                guard let interruption = Self.interruption(from: notification) else {
                    return
                }

                notifications.yield(.interruption(interruption))
            }
        )
        #endif
    }

    #if os(iOS)
    private static func interruption(
        from notification: Notification
    ) -> AudioCaptureInterruption? {
        guard
            let rawType = notification.userInfo?[
                AVAudioSessionInterruptionTypeKey
            ] as? UInt,
            let interruptionType = AVAudioSession.InterruptionType(
                rawValue: rawType
            )
        else {
            return nil
        }

        switch interruptionType {
        case .began:
            return .began
        case .ended:
            let rawOptions = notification.userInfo?[
                AVAudioSessionInterruptionOptionKey
            ] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(
                rawValue: rawOptions
            )
            return .ended(shouldResume: options.contains(.shouldResume))
        @unknown default:
            return nil
        }
    }
    #endif

    private static func bufferSize(
        duration: Duration,
        sampleRate: Double
    ) -> AVAudioFrameCount {
        let components = duration.components
        let seconds = Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
        let requestedFrames = ceil(seconds * sampleRate)
        let clampedFrames = min(
            max(requestedFrames, 1),
            Double(AVAudioFrameCount.max)
        )

        return AVAudioFrameCount(clampedFrames)
    }
}
