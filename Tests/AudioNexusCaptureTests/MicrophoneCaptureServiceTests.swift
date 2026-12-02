@testable import AudioNexusCapture
import AudioNexusCore
import Foundation
import Synchronization
import Testing

@Test
func stopDuringPermissionPromptCancelsTheStart() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)

    let startTask = Task { try await service.start() }
    try await waitUntil { await service.state == .starting }

    await service.stop()
    #expect(await service.state == .idle)

    // The prompt is answered after stop(): the start must not proceed.
    platform.answerPermission(true)

    await #expect(throws: AudioCaptureError.cancelled) {
        try await startTask.value
    }
    #expect(await service.state == .idle)
    #expect(platform.engineStartCount == 0)
    #expect(platform.sessionConfigureCount == 0)
}

@Test
func startAfterCancelledStartIsNotAffectedByTheStaleAttempt() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)

    let cancelledStart = Task { try await service.start() }
    try await waitUntil { await service.state == .starting }
    await service.stop()

    let secondStart = Task { try await service.start() }
    try await waitUntil { await service.state == .starting }

    // One answer per pending request; the first request is the cancelled one.
    platform.answerPermission(true)
    platform.answerPermission(true)

    await #expect(throws: AudioCaptureError.cancelled) {
        try await cancelledStart.value
    }
    try await secondStart.value
    #expect(await service.state == .recording)
    #expect(platform.engineStartCount == 1)
    await service.stop()
}

@Test
func deniedPermissionStillThrowsPermissionDenied() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)
    platform.answerPermission(false)

    await #expect(throws: AudioCaptureError.permissionDenied) {
        try await service.start()
    }
    #expect(await service.state == .idle)
}

@Test
func interruptionNotificationsAreHandledInArrivalOrder() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)
    platform.answerPermission(true)
    try await service.start()

    // Delivered back to back, as the system can when an interruption is brief.
    platform.send(.interruption(.began))
    platform.send(.interruption(.ended(shouldResume: true)))
    try await waitUntil { platform.engine?.resumeCount == 1 }
    try await waitUntil { await service.state == .recording }

    #expect(platform.engine?.pauseCount == 1)
    await service.stop()
}

@Test
func stoppedEngineAfterConfigurationChangeEndsTheSession() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)
    let events = await service.events()
    platform.answerPermission(true)
    try await service.start()

    platform.engine?.isRunning = false
    platform.send(.engineConfigurationChanged)
    try await waitUntil { await service.state == .idle }

    #expect(platform.engine?.stopCount == 1)

    let collected = await collectEvents(from: events, until: .stateChanged(.idle))
    #expect(collected.contains(.routeChanged))
    #expect(collected.contains(.failed(.engineStopped)))
}

@Test
func runningEngineAfterConfigurationChangeKeepsRecording() async throws {
    let platform = FakeCapturePlatform()
    let service = MicrophoneCaptureService(platform: platform)
    platform.answerPermission(true)
    try await service.start()

    platform.send(.engineConfigurationChanged)
    platform.send(.routeChanged)
    // A later, ordered notification proves both earlier ones were handled.
    platform.send(.interruption(.began))
    try await waitUntil { await service.state == .interrupted }

    #expect(platform.engine?.stopCount == 0)
    await service.stop()
}

@Test
func releasingTheServiceTearsDownTheEngineAndFinishesTheStream() async throws {
    let platform = FakeCapturePlatform()
    var service: MicrophoneCaptureService? = MicrophoneCaptureService(
        platform: platform
    )
    let events = try #require(await service?.events())
    platform.answerPermission(true)
    try await service?.start()
    #expect(platform.engine?.stopCount == 0)

    service = nil

    // The loop only exits once the stream is finished by the service's deinit.
    for await _ in events {}

    #expect(platform.engine?.stopCount == 1)
    #expect(platform.sessionDeactivateCount == 1)
}

// MARK: - Fakes and helpers

private final class FakeEngine: CaptureEngine, @unchecked Sendable {
    // Test-only counters; the service touches them from its actor and the
    // test reads them after awaiting, so a lock keeps them race-free.
    private let values = Mutex((running: true, pause: 0, resume: 0, stop: 0))

    var isRunning: Bool {
        get { values.withLock { $0.running } }
        set { values.withLock { $0.running = newValue } }
    }
    var pauseCount: Int { values.withLock { $0.pause } }
    var resumeCount: Int { values.withLock { $0.resume } }
    var stopCount: Int { values.withLock { $0.stop } }

    func pause() { values.withLock { $0.pause += 1 } }
    func resume() throws { values.withLock { $0.resume += 1 } }
    func stop() { values.withLock { $0.stop += 1 } }
}

private final class FakeCapturePlatform: CapturePlatform, Sendable {
    private struct Counters {
        var engineStarts = 0
        var sessionConfigures = 0
        var sessionDeactivates = 0
        var engine: FakeEngine?
        var notifications: AsyncStream<CapturePlatformNotification>.Continuation?
    }

    private let counters = Mutex(Counters())
    private let permissionAnswers: AsyncStream<Bool>
    private let permissionContinuation: AsyncStream<Bool>.Continuation

    init() {
        let answers = AsyncStream.makeStream(of: Bool.self)
        permissionAnswers = answers.stream
        permissionContinuation = answers.continuation
    }

    var engineStartCount: Int { counters.withLock { $0.engineStarts } }
    var sessionConfigureCount: Int { counters.withLock { $0.sessionConfigures } }
    var sessionDeactivateCount: Int { counters.withLock { $0.sessionDeactivates } }
    var engine: FakeEngine? { counters.withLock { $0.engine } }

    /// Answers the next unanswered permission request. Answers queue, so it
    /// may be called before or after the service asks.
    func answerPermission(_ granted: Bool) {
        permissionContinuation.yield(granted)
    }

    func send(_ notification: CapturePlatformNotification) {
        counters.withLock { $0.notifications }?.yield(notification)
    }

    func requestMicrophonePermission() async -> Bool {
        // The shared iterator hands each request its own queued answer.
        var iterator = permissionAnswers.makeAsyncIterator()
        return await iterator.next() ?? false
    }

    func configureAudioSession() throws {
        counters.withLock { $0.sessionConfigures += 1 }
    }

    func deactivateAudioSession() {
        counters.withLock { $0.sessionDeactivates += 1 }
    }

    func startEngine(
        configuration: AudioCaptureConfiguration,
        frames: AsyncStream<AudioCaptureEvent>.Continuation,
        notifications: AsyncStream<CapturePlatformNotification>.Continuation
    ) throws -> any CaptureEngine {
        let engine = FakeEngine()
        counters.withLock {
            $0.engineStarts += 1
            $0.engine = engine
            $0.notifications = notifications
        }
        return engine
    }
}

private struct WaitTimeout: Error {}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
        guard ContinuousClock.now < deadline else {
            throw WaitTimeout()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func collectEvents(
    from events: AsyncStream<AudioCaptureEvent>,
    until terminator: AudioCaptureEvent
) async -> [AudioCaptureEvent] {
    var collected: [AudioCaptureEvent] = []
    for await event in events {
        collected.append(event)
        if event == terminator { break }
    }
    return collected
}
