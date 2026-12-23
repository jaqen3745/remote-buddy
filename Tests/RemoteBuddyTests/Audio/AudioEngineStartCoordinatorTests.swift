import Foundation
import Testing
@testable import RemoteBuddy

@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import RemoteBuddy

private enum AudioEngineStartTestError: Error {
    case expectedFailure
}

private final class LockedLogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class LockedIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@Suite("Audio engine start coordinator")
struct AudioEngineStartCoordinatorTests {
    @Test func coordinatorReturnsReadyWhenWorkCompletesBeforeTimeout() {
        let coordinator = AudioEngineStartCoordinator(timeout: 0.5)
        let cleanupCount = LockedIntBox()
        let outcome = coordinator.run(
            operationID: 1,
            attempt: 1,
            work: { token in
                #expect(!token.isCancelled)
                return 42
            },
            cleanup: {
                cleanupCount.increment()
            }
        )
        guard case .ready(let value) = outcome else {
            Issue.record("Expected ready outcome")
            return
        }
        #expect(value == 42)
        #expect(cleanupCount.current == 0)
    }

    @Test func coordinatorCancelsTokenRunsCleanupAndUnblocksOnTimeout() {
        let gate = DispatchSemaphore(value: 0)
        let cleanupDone = DispatchSemaphore(value: 0)
        let workDone = DispatchSemaphore(value: 0)
        let tokenCancelledAfterUnblock = LockedIntBox()
        defer { gate.signal() }

        let coordinator = AudioEngineStartCoordinator(timeout: 0.05)
        let outcome: AudioEngineStartOutcome<Int> = coordinator.run(
            operationID: 2,
            attempt: 1,
            work: { token in
                _ = gate.wait(timeout: .now() + 2)
                if token.isCancelled {
                    tokenCancelledAfterUnblock.increment()
                }
                workDone.signal()
                return 99
            },
            cleanup: {
                cleanupDone.signal()
            }
        )

        guard case .timedOut = outcome else {
            Issue.record("Expected timedOut outcome")
            return
        }
        gate.signal()
        #expect(cleanupDone.wait(timeout: .now() + 1) == .success)
        #expect(workDone.wait(timeout: .now() + 1) == .success)
        #expect(tokenCancelledAfterUnblock.current == 1)
    }

    @Test func coordinatorCleansUpExactlyOnceAfterBlockedWorkReturns() {
        let queue = DispatchQueue(label: "test.audio.start.cleanup")
        let workStarted = DispatchSemaphore(value: 0)
        let allowWorkToFinish = DispatchSemaphore(value: 0)
        let cleanupCount = LockedIntBox()
        let stages = LockedLogBox()
        let coordinator = AudioEngineStartCoordinator(timeout: 0.05, queueFactory: { _, _ in queue })
        let outcome: AudioEngineStartOutcome<Int> = coordinator.run(
            operationID: 3,
            attempt: 1,
            work: { token in
                workStarted.signal()
                _ = allowWorkToFinish.wait(timeout: .now() + 5)
                #expect(token.isCancelled)
                stages.append("work finished")
                return 7
            },
            cleanup: {
                cleanupCount.increment()
                stages.append("cleanup")
            }
        )
        #expect(workStarted.wait(timeout: .now() + 1) == .success)
        if case .timedOut = outcome {} else { Issue.record("Expected timedOut outcome") }
        #expect(cleanupCount.current == 0)
        allowWorkToFinish.signal()
        queue.sync {}
        #expect(cleanupCount.current == 1)
        #expect(stages.values == ["work finished", "cleanup"])
    }

    @Test func blockedAudioGraphBuildTimesOutBoundedlyAndKeepsQueueMoving() async {
        guard let device = CoreAudioDeviceCatalog.outputDevices().first else { return }
        let logs = LockedLogBox()
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate.signal() } }

        let attempts = LockedIntBox()
        let output = VirtualAudioOutput(
            logger: logs.append,
            engineStartCoordinator: AudioEngineStartCoordinator(timeout: 0.05),
            audioGraphFactory: { recordStage in
                recordStage("create_engine")
                let attempt = attempts.increment()
                if attempt <= 2 {
                    _ = gate.wait(timeout: .now() + 5)
                }
                throw AudioEngineStartTestError.expectedFailure
            }
        )

        let first = AsyncStream<(Bool, Duration)>.makeStream()
        let startedAt = ContinuousClock.now
        output.configureAsync(deviceUID: device.uid) { ok in
            // Measure the audio queue's response, excluding delays resuming the test task.
            first.continuation.yield((ok, startedAt.duration(to: .now)))
            first.continuation.finish()
        }
        var firstResults: [Bool] = []
        for await (value, elapsed) in first.stream {
            firstResults.append(value)
            // Allow for busy CI runners, but fail before the five-second gate opens on its own.
            #expect(elapsed < .seconds(4))
        }
        #expect(firstResults == [false])
        #expect(attempts.current == 2)
        #expect(logs.values.contains {
            $0.contains("phase=timed_out") && $0.contains("last_stage=create_engine")
        })

        let second = AsyncStream<Bool>.makeStream()
        output.configureAsync(deviceUID: device.uid) { ok in
            second.continuation.yield(ok)
            second.continuation.finish()
        }
        var secondResults: [Bool] = []
        for await value in second.stream { secondResults.append(value) }

        #expect(secondResults == [false])
        #expect(logs.values.contains { $0.contains("operation_id=2 phase=started") })
    }

    @Test func coordinatorShortCircuitsWhenAbandonedWorkerLimitIsReachedAndRecoversAfterRelease() {
        let gate = DispatchSemaphore(value: 0)
        let cleanupDone = DispatchSemaphore(value: 0)
        let started = LockedIntBox()
        defer { gate.signal() }

        let coordinator = AudioEngineStartCoordinator(timeout: 0.05, maxAbandonedWorkers: 1)
        let first: AudioEngineStartOutcome<Int> = coordinator.run(
            operationID: 10,
            attempt: 1,
            work: { _ in
                started.increment()
                _ = gate.wait(timeout: .now() + 2)
                return 1
            },
            cleanup: {
                cleanupDone.signal()
            }
        )
        if case .timedOut = first {} else { Issue.record("Expected first attempt to time out") }
        #expect(coordinator.abandonedWorkerCount == 1)

        // While the abandoned worker limit is reached, additional attempts short-circuit without spawning new work.
        let second: AudioEngineStartOutcome<Int> = coordinator.run(
            operationID: 11,
            attempt: 1,
            work: { _ in
                started.increment()
                return 2
            },
            cleanup: {}
        )
        guard case .saturated(let abandonedWorkers) = second else {
            Issue.record("Expected saturated coordinator to short-circuit with .saturated")
            return
        }
        #expect(abandonedWorkers == 1)
        #expect(started.current == 1)

        // Once the wedged worker finishes and cleans up, new work is admitted again.
        gate.signal()
        #expect(cleanupDone.wait(timeout: .now() + 1) == .success)
        let deadline = Date().addingTimeInterval(1)
        while coordinator.abandonedWorkerCount > 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        #expect(coordinator.abandonedWorkerCount == 0)

        let third: AudioEngineStartOutcome<Int> = coordinator.run(
            operationID: 12,
            attempt: 1,
            work: { _ in
                started.increment()
                return 3
            },
            cleanup: {}
        )
        guard case .ready(let value) = third else {
            Issue.record("Expected coordinator to recover after abandoned worker released")
            return
        }
        #expect(value == 3)
        #expect(started.current == 2)
    }

    @Test func virtualAudioOutputConfigurationChangeHandlerIsThreadSafe() {
        let output = VirtualAudioOutput(logger: { _ in })
        let invoked = LockedIntBox()
        output.onConfigurationChange = {
            invoked.increment()
        }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            output.notifyConfigurationChange()
        }
        #expect(invoked.current == 8)
    }
}

@Suite("ATVV stream start ordering")
struct AudioStreamStartTests {
    @Test func onlyDistinctExplicitIdentifiersReplaceAnActiveStream() {
        #expect(!ATVVStreamStartPolicy.shouldReplaceStream(isStreaming: true, activeSessionID: nil, incomingSessionID: 7))
        #expect(!ATVVStreamStartPolicy.shouldReplaceStream(isStreaming: true, activeSessionID: 7, incomingSessionID: 7))
        #expect(!ATVVStreamStartPolicy.shouldReplaceStream(isStreaming: true, activeSessionID: 7, incomingSessionID: nil))
        #expect(!ATVVStreamStartPolicy.shouldReplaceStream(isStreaming: false, activeSessionID: 7, incomingSessionID: 8))
        #expect(ATVVStreamStartPolicy.shouldReplaceStream(isStreaming: true, activeSessionID: 7, incomingSessionID: 8))
    }

    @Test func lateControlStartPreservesPartialFramesPredictorAndFilterHistory() {
        let decoder = ATVVAudioDecoder()
        let reference = ATVVAudioDecoder()
        #expect(decoder.beginStream())
        #expect(reference.beginStream())
        let first = Data(repeating: 0x37, count: 120)
        #expect(decoder.append(first, frameSize: 120, gainDB: 0) == reference.append(first, frameSize: 120, gainDB: 0))
        let partial = Data(repeating: 0x24, count: 37)
        #expect(decoder.append(partial, frameSize: 120, gainDB: 0).isEmpty)
        _ = reference.append(partial, frameSize: 120, gainDB: 0)
        #expect(!decoder.beginStream()) // late or duplicate 0x04
        #expect(decoder.pendingByteCount == 37)
        let tail = Data(repeating: 0x56, count: 83)
        #expect(decoder.append(tail, frameSize: 120, gainDB: 0) == reference.append(tail, frameSize: 120, gainDB: 0))
        decoder.reset()
        #expect(decoder.beginStream())
        let clean = ATVVAudioDecoder()
        #expect(clean.beginStream())
        #expect(decoder.append(first, frameSize: 120, gainDB: 0) == clean.append(first, frameSize: 120, gainDB: 0))
    }
}

@Suite("Audio startup generation lifecycle")
@MainActor
struct AudioStartupGenerationLifecycleTests {
    @Test func staleAudioStartupCannotStopNewSession() async throws {
        let values = EphemeralUserDefaults()
        let model = BridgeAppModel(settings: AppSettings(defaults: values))
        model.started = true
        defer { model.started = false }
        model.audio.startupGeneration = 2
        model.audio.output.registerPendingVoiceBuffer()
        model.finishAudioStartup(generation: 1, configurationGeneration: 1, configured: false, devices: [])
        // Wait for the actual production cleanup queue; no live HAL device is allocated.
        await withCheckedContinuation { continuation in
            model.audio.preparationQueue.async { continuation.resume() }
        }
        #expect(model.audio.output.pendingVoiceBufferCountForDiagnostics == 1)
    }

    @Test func startupAlwaysTargetsOwnedMicrophoneAndRejectsStaleEnumeration() throws {
        let values = EphemeralUserDefaults()
        let settings = AppSettings(defaults: values)
        let model = BridgeAppModel(settings: settings)
        model.started = true
        defer { model.started = false }
        model.audio.startupGeneration = 2
        // Represents the main-actor handoff after a slow background enumeration.
        var requests: [String] = []
        model.prepareAudioStartup(generation: 1, devices: [], configureOutput: { uid, _ in requests.append(uid) })
        #expect(requests.isEmpty)
        model.prepareAudioStartup(generation: 2, devices: [], configureOutput: { uid, _ in requests.append(uid) })
        #expect(requests == [BuddyMicrophoneDevicePolicy.deviceUID])
        #expect(settings.selectedAudioDeviceUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(model.audio.output.pendingVoiceBufferCountForDiagnostics == 0)
    }
}
