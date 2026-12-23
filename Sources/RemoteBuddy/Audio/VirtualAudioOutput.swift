@preconcurrency import AVFoundation
import AudioExceptionGuard
import AudioToolbox
import CoreAudio
import Foundation

final class VirtualAudioOutput: @unchecked Sendable {
    struct OutputState {
        var ready = false
        var healthy = false
        var engineRunning = false
        var playerPlaying = false
        var selectedDevice: AudioDeviceInfo?
        var actualDevice: AudioDeviceInfo?
        var status = LocalizedMessage("audio.output.none_selected")
        var route = "default_input={unknown} default_output={unknown} default_system_output={unknown}"
    }

    struct PendingDeliveryCounters {
        var buffers = 0
        var samples = 0
    }

    struct DrainRequest: @unchecked Sendable {
        let source: String
        let operationID: UInt64
        let startedAtUptime: TimeInterval
        let requestedOnMainThread: Bool
        let deadline: TimeInterval?
        let completion: (VirtualAudioDrainOutcome) -> Void
    }

    private struct BuiltAudioGraph {
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let device: AudioDeviceInfo
    }

    private struct AudioGraphConfigurationFailure: Error {
        let status: LocalizedMessage
        let log: String
    }

    private final class AudioGraphBuildTelemetry: @unchecked Sendable {
        private let lock = NSLock()
        private var lastStage: String?
        private var cleanupEngine: AVAudioEngine?
        private var cleanupPlayer: AVAudioPlayerNode?

        func record(stage: String) {
            lock.lock()
            lastStage = stage
            lock.unlock()
        }

        func recordGraph(engine: AVAudioEngine, player: AVAudioPlayerNode) {
            lock.lock()
            cleanupEngine = engine
            cleanupPlayer = player
            lock.unlock()
        }

        var currentStage: String? {
            lock.lock()
            defer { lock.unlock() }
            return lastStage
        }

        func tearDownOrphanedGraph() {
            lock.lock()
            let engine = cleanupEngine
            let player = cleanupPlayer
            cleanupEngine = nil
            cleanupPlayer = nil
            lock.unlock()
            if let player {
                _ = RemoteBuddyTryStopAudioPlayerNode(player)
            }
            if let engine {
                _ = RemoteBuddyTryStopAudioEngine(engine)
            }
        }
    }

    private struct DetachedAudioGraph: @unchecked Sendable {
        let engine: AVAudioEngine?
        let player: AVAudioPlayerNode?

        var isEmpty: Bool { engine == nil && player == nil }

        func stop() {
            if let player { _ = RemoteBuddyTryStopAudioPlayerNode(player) }
            if let engine { _ = RemoteBuddyTryStopAudioEngine(engine) }
        }
    }

    var engine: AVAudioEngine?
    var player: AVAudioPlayerNode?
    var engineConfigurationObserver: NSObjectProtocol?
    var engineConfigurationGeneration: UInt64 = 0
    let rejectedWriteLock = NSLock()
    var rejectedWriteCount = 0
    var lastRejectedWriteLogUptime = -TimeInterval.infinity
    let playbackLock = NSLock()
    var pendingVoiceBufferCount = 0
    var pendingVoiceSampleCount = 0
    var pendingStartupLeadSampleCount = 0
    var pendingPreRollSampleCount = 0
    var preRollSampleBudget = 0
    var playbackGeneration: UInt64 = 0
    private var startup = VoicePlaybackStartup()
    var playbackCounters = VirtualAudioPlaybackCounters()
    var playbackCountersByDeliveryGeneration: [Int: VirtualAudioPlaybackCounters] = [:]
    var pendingByDeliveryGeneration: [Int: PendingDeliveryCounters] = [:]
    let audibilityCache = AudibilityCache()
    var pendingDrainLogContexts: [String] = []
    var drainRequests: [DrainRequest] = []
    var drainGeneration: UInt64 = 0
    var nextDrainOperationID: UInt64 = 0
    let logger: (String) -> Void
    let scheduleDrainDeadline: OperationScheduler
    let uptime: () -> TimeInterval
    let drainReporter: VirtualAudioDrainReporter
    let engineQueue: DispatchQueue
    let engineQueueKey = DispatchSpecificKey<Void>()
    let engineStartCoordinator: AudioEngineStartCoordinator
    typealias AudioGraphFactory = @Sendable (_ recordStage: (String) -> Void) throws -> (engine: AVAudioEngine, player: AVAudioPlayerNode)
    let audioGraphFactory: AudioGraphFactory
    var nextConfigurationOperationID: UInt64 = 0
    let outputStateLock = NSLock()
    var outputState = OutputState()
    var cachedOutputState: OutputState {
        outputStateLock.lock()
        defer { outputStateLock.unlock() }
        return outputState
    }

    // This lock protects values only. Never hold it across AVAudioEngine or HAL calls.
    func updateOutputState(_ update: (inout OutputState) -> Void) {
        outputStateLock.lock()
        let previousID = outputState.selectedDevice?.id
        update(&outputState)
        let newID = outputState.selectedDevice?.id
        outputStateLock.unlock()
        if previousID != newID {
            invalidateAudibilityCache()
        }
    }
    private let sourceFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    var selectedDevice: AudioDeviceInfo? { cachedOutputState.selectedDevice }
    private(set) var status: LocalizedMessage {
        get { cachedOutputState.status }
        set { updateOutputState { $0.status = newValue } }
    }
    private var configurationChangeHandler: (@Sendable () -> Void)?
    var onConfigurationChange: (@Sendable () -> Void)? {
        get {
            outputStateLock.lock()
            defer { outputStateLock.unlock() }
            return configurationChangeHandler
        }
        set {
            outputStateLock.lock()
            configurationChangeHandler = newValue
            outputStateLock.unlock()
        }
    }

    func notifyConfigurationChange() {
        onConfigurationChange?()
    }

    init(
        logger: @escaping (String) -> Void = { AppLogger.shared.write($0) },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scheduleDrainDeadline: @escaping OperationScheduler = ScheduledOperation.mainQueue,
        engineQueue: DispatchQueue = DispatchQueue(
            label: "RemoteBuddy.audioOutput.engine",
            qos: .userInitiated
        ),
        engineStartCoordinator: AudioEngineStartCoordinator = AudioEngineStartCoordinator(),
        audioGraphFactory: @escaping AudioGraphFactory = { recordStage in
            recordStage("create_engine")
            let engine = AVAudioEngine()
            recordStage("create_player")
            return (engine, AVAudioPlayerNode())
        }
    ) {
        self.logger = logger
        self.uptime = uptime
        self.drainReporter = VirtualAudioDrainReporter(logger: logger, uptime: uptime)
        self.scheduleDrainDeadline = scheduleDrainDeadline
        self.engineQueue = engineQueue
        self.engineStartCoordinator = engineStartCoordinator
        self.audioGraphFactory = audioGraphFactory
        engineQueue.setSpecific(key: engineQueueKey, value: ())
    }

    deinit {
        // Any queue work that acquired self has returned before deinit. Move
        // hardware ownership and pending replies out without retaining self.
        let graph = detachAudioGraph()
        let requests = drainRequests
        let contexts = pendingVoiceBufferCount > 0 ? pendingDrainLogContexts : []
        let buffers = pendingVoiceBufferCount
        let samples = pendingVoiceSampleCount
        let reporter = drainReporter
        let teardown: @Sendable () -> Void = {
            for context in contexts {
                AppLogger.shared.write("AUDIO PLAYBACK interrupted \(context)")
            }
            graph.stop()
            reporter.complete(requests, outcome: .forced, phase: "completed",
                result: "forced", reason: "output_stop", pendingBuffers: 0, pendingSamples: 0,
                interruptedBuffers: buffers, interruptedSamples: samples)
        }
        if graph.isEmpty || DispatchQueue.getSpecific(key: engineQueueKey) != nil {
            teardown()
        } else {
            engineQueue.async(execute: teardown)
        }
    }

    /// Counts one buffer as queued for playback. Together with
    /// `scheduledVoiceBufferDidFinish` this drives the pending-buffer count that
    /// draining waits on, so it is the single seam a test can use to arm drain
    /// bookkeeping without a live output device.
    func registerPendingVoiceBuffer() {
        playbackLock.lock()
        pendingVoiceBufferCount += 1
        playbackLock.unlock()
    }

    var pendingVoiceBufferCountForDiagnostics: Int {
        playbackLock.lock()
        defer { playbackLock.unlock() }
        return pendingVoiceBufferCount
    }

    var hasAllocatedOutputResources: Bool {
        cachedOutputState.selectedDevice != nil
    }

    var isConfigurationHealthyForDiagnostics: Bool {
        cachedOutputState.healthy
    }

    private func isCurrentConfigurationOperation(_ operationID: UInt64) -> Bool {
        playbackLock.lock()
        defer { playbackLock.unlock() }
        return nextConfigurationOperationID == operationID
    }

    func configureAsync(deviceUID: String, completion: @escaping @Sendable (Bool) -> Void) {
        playbackLock.lock()
        nextConfigurationOperationID &+= 1
        let operationID = nextConfigurationOperationID
        playbackLock.unlock()
        let requestedAt = uptime()
        logger("AUDIO CONFIGURE operation_id=\(operationID) phase=requested result=pending queue=audio_output")
        engineQueue.async { [weak self] in
            guard let self else { return }
            let startedAt = self.uptime()
            self.logger(
                "AUDIO CONFIGURE operation_id=\(operationID) phase=started result=pending queue=audio_output " +
                    "queue_wait_ms=\(max(0, Int((startedAt - requestedAt) * 1_000)))"
            )
            let configured = self.configureOnEngineQueue(deviceUID: deviceUID, operationID: operationID)
            self.logger(
                "AUDIO CONFIGURE operation_id=\(operationID) phase=completed " +
                    "result=\(configured ? "ready" : "failed") reason=\(configured ? "ready" : "configure_failed") " +
                    "status_key=\(self.status.key) queue=audio_output " +
                    "elapsed_ms=\(max(0, Int((self.uptime() - requestedAt) * 1_000)))"
            )
            completion(configured)
        }
    }

    @discardableResult
    private func configureOnEngineQueue(deviceUID: String, operationID: UInt64) -> Bool {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        let startedAtUptime = uptime()
        let elapsedMilliseconds: @Sendable () -> Int = {
            max(0, Int((self.uptime() - startedAtUptime) * 1_000))
        }
        guard isCurrentConfigurationOperation(operationID) else {
            logger(
                "AUDIO CONFIGURE operation_id=\(operationID) phase=cancelled result=superseded " +
                    "stage=before_start queue=audio_output elapsed_ms=\(elapsedMilliseconds())"
            )
            return false
        }
        let logStage: @Sendable (String) -> Void = { stage in
            self.logger(
                "AUDIO CONFIGURE operation_id=\(operationID) phase=applying result=pending " +
                    "stage=\(stage) queue=audio_output elapsed_ms=\(elapsedMilliseconds())"
            )
        }
        let previousState = diagnosticState()
        logStage("stop_previous")
        stopOnEngineQueue()
        guard !deviceUID.isEmpty else {
            status = LocalizedMessage("audio.output.none_selected")
            logger(
                "AUDIO CONFIGURE skipped reason=no_selected_device queue=audio_output " +
                    "elapsed_ms=\(elapsedMilliseconds()) previous={\(previousState)}"
            )
            return false
        }

        let maximumAttempts = 2
        var builtGraph: BuiltAudioGraph?
        for attempt in 1...maximumAttempts {
            guard isCurrentConfigurationOperation(operationID) else {
                logger(
                    "AUDIO CONFIGURE operation_id=\(operationID) attempt=\(attempt) " +
                        "phase=cancelled result=superseded stage=before_attempt queue=audio_output " +
                        "elapsed_ms=\(elapsedMilliseconds())"
                )
                return false
            }
            let telemetry = AudioGraphBuildTelemetry()
            let recordStage: @Sendable (String) -> Void = { stage in
                telemetry.record(stage: stage)
                logStage(stage)
            }
            let outcome: AudioEngineStartOutcome<BuiltAudioGraph> = engineStartCoordinator.run(
                operationID: operationID,
                attempt: attempt,
                work: { token in
                    try self.buildAndStartAudioGraph(
                        deviceUID: deviceUID,
                        previousState: previousState,
                        elapsedMilliseconds: elapsedMilliseconds,
                        recordStage: recordStage,
                        telemetry: telemetry,
                        token: token
                    )
                },
                cleanup: {
                    telemetry.tearDownOrphanedGraph()
                }
            )
            switch outcome {
            case .ready(let built):
                builtGraph = built
            case .failed(let error):
                telemetry.tearDownOrphanedGraph()
                if let failure = error as? AudioGraphConfigurationFailure {
                    status = failure.status
                    logger(failure.log)
                } else {
                    status = LocalizedMessage(
                        "audio.output.start_failed",
                        arguments: [error.localizedDescription]
                    )
                    logger(
                        "AUDIO ERROR start_failed " + AppLogger.errorFields(error) + " " +
                            "queue=audio_output elapsed_ms=\(elapsedMilliseconds()) " +
                            "state={\(diagnosticState())}"
                    )
                }
                return false
            case .timedOut:
                let lastStage = telemetry.currentStage ?? "unknown"
                logger(
                    "AUDIO CONFIGURE operation_id=\(operationID) attempt=\(attempt) " +
                        "phase=timed_out result=failed reason=prepare_timeout " +
                        "last_stage=\(lastStage) queue=audio_output elapsed_ms=\(elapsedMilliseconds())"
                )
                if attempt < maximumAttempts {
                    guard isCurrentConfigurationOperation(operationID) else {
                        logger(
                            "AUDIO CONFIGURE operation_id=\(operationID) attempt=\(attempt) " +
                                "phase=cancelled result=superseded stage=before_retry queue=audio_output " +
                                "elapsed_ms=\(elapsedMilliseconds())"
                        )
                        return false
                    }
                    logger(
                        "AUDIO CONFIGURE retry operation_id=\(operationID) next_attempt=\(attempt + 1) " +
                            "reason=prepare_timeout queue=audio_output"
                    )
                    continue
                }
                status = LocalizedMessage("audio.output.selected_unavailable")
                return false
            case .saturated(let abandonedWorkers):
                logger(
                    "AUDIO CONFIGURE operation_id=\(operationID) attempt=\(attempt) " +
                        "phase=rejected result=failed reason=abandoned_worker_limit " +
                        "abandoned_workers=\(abandonedWorkers) queue=audio_output " +
                        "elapsed_ms=\(elapsedMilliseconds())"
                )
                status = LocalizedMessage("audio.output.selected_unavailable")
                return false
            }
            if builtGraph != nil {
                break
            }
        }

        guard let built = builtGraph else {
            status = LocalizedMessage("audio.output.selected_unavailable")
            return false
        }

        let engine = built.engine
        let player = built.player
        let device = built.device
        var accepted = false
        defer {
            if !accepted {
                _ = RemoteBuddyTryStopAudioPlayerNode(player)
                _ = RemoteBuddyTryStopAudioEngine(engine)
            }
        }
        guard isCurrentConfigurationOperation(operationID) else {
            logger(
                "AUDIO CONFIGURE operation_id=\(operationID) phase=cancelled result=superseded " +
                    "stage=before_install queue=audio_output elapsed_ms=\(elapsedMilliseconds())"
            )
            return false
        }

        logStage("start_player")
        guard AudioPlayerNodeSafety.play(player) else {
            status = LocalizedMessage("audio.output.selected_unavailable")
            logger(
                "AUDIO ERROR player_start_exception " +
                    "queue=audio_output elapsed_ms=\(elapsedMilliseconds()) " +
                    "target={\(CoreAudioDeviceCatalog.deviceDiagnostic(device))}"
            )
            return false
        }
        self.engine = engine
        self.player = player
        updateOutputState { $0.selectedDevice = device }
        observeConfigurationChanges(for: engine)
        logStage("verify_output")
        refreshOutputStateOnEngineQueue()
        guard isReadyForVoicePlayback else {
            // Capture before teardown clears the engine and selected/actual route.
            let snapshot = diagnosticSnapshot()
            logger(
                "AUDIO CONFIGURE failed reason=verify_output queue=audio_output " +
                    "elapsed_ms=\(elapsedMilliseconds()) " +
                    "engine_running=\(snapshot.engineRunning) player_playing=\(snapshot.playerPlaying) " +
                    "bound_to_selected=\(snapshot.boundToSelectedDevice.map(String.init) ?? "unknown") " +
                    "audibility_healthy=\(snapshot.audibilityHealthy) state={\(diagnosticState())}"
            )
            stopOnEngineQueue()
            status = LocalizedMessage("audio.output.selected_unavailable")
            return false
        }
        accepted = true
        status = LocalizedMessage("audio.output.current_format", arguments: [BuddyMicrophoneDevicePolicy.displayName(for: device)])
        logger(
            "AUDIO READY target={\(CoreAudioDeviceCatalog.deviceDiagnostic(device))} " +
                "elapsed_ms=\(elapsedMilliseconds()) " +
                "queue=audio_output state={\(diagnosticState())}"
        )
        return true
    }

    private func buildAndStartAudioGraph(
        deviceUID: String,
        previousState: String,
        elapsedMilliseconds: @escaping @Sendable () -> Int,
        recordStage: @escaping @Sendable (String) -> Void,
        telemetry: AudioGraphBuildTelemetry,
        token: AudioEngineStartToken
    ) throws -> BuiltAudioGraph {
        recordStage("enumerate_devices")
        let availableDevices = CoreAudioDeviceCatalog.outputDevices()
        guard let device = BuddyMicrophoneDevicePolicy.resolveOutputDevice(for: deviceUID, in: availableDevices) else {
            throw AudioGraphConfigurationFailure(
                status: LocalizedMessage("audio.output.selected_unavailable"),
                log: "AUDIO CONFIGURE failed reason=selected_device_unavailable " +
                    "queue=audio_output elapsed_ms=\(elapsedMilliseconds()) " +
                    "available={\(CoreAudioDeviceCatalog.outputDevicesDiagnostic(availableDevices))}"
            )
        }
        logger(
            "AUDIO CONFIGURE begin queue=audio_output target={\(CoreAudioDeviceCatalog.deviceDiagnostic(device))} " +
                "elapsed_ms=\(elapsedMilliseconds()) previous={\(previousState)}"
        )

        recordStage("repair_audibility")
        let audibilityRepair = CoreAudioDeviceCatalog.ensureVirtualAudioDeviceAudible(device)
        invalidateAudibilityCache()
        if audibilityRepair.applicable {
            logger(
                "AUDIO AUDIBILITY repair " +
                    "device_kind=\(VirtualAudioDeviceDiagnosticKind.classify(device).rawValue) " +
                    "unmute_attempted=\(audibilityRepair.unmuteAttempted) " +
                    "volume_restore_attempted=\(audibilityRepair.volumeRestoreAttempted) " +
                    "write_failed=\(audibilityRepair.writeFailed) " +
                    "before={\(audibilityRepair.before.diagnostic)} " +
                    "after={\(audibilityRepair.after.diagnostic)} " +
                    "result=\(audibilityRepair.isReady ? "ready" : "below_minimum")"
            )
        }
        guard audibilityRepair.isReady else {
            throw AudioGraphConfigurationFailure(
                status: LocalizedMessage("audio.output.selected_unavailable"),
                log: "AUDIO CONFIGURE failed reason=virtual_device_level_below_minimum " +
                    "queue=audio_output elapsed_ms=\(elapsedMilliseconds()) " +
                    "device_kind=\(VirtualAudioDeviceDiagnosticKind.classify(device).rawValue)"
            )
        }
        guard !token.isCancelled else { throw AudioEngineStartError.cancelled }

        recordStage("build_graph")
        let (engine, player) = try audioGraphFactory(recordStage)
        telemetry.recordGraph(engine: engine, player: player)
        recordStage("attach_player")
        let attached = RemoteBuddyTryAttachAudioPlayer(engine, player)
        recordStage("open_output_unit")
        guard attached, let outputUnit = RemoteBuddyAudioEngineOutputUnit(engine) else {
            throw AudioGraphConfigurationFailure(
                status: LocalizedMessage("audio.output.core_audio_open_failed"),
                log: "AUDIO CONFIGURE failed reason=no_output_unit queue=audio_output " +
                    "elapsed_ms=\(elapsedMilliseconds()) target={\(CoreAudioDeviceCatalog.deviceDiagnostic(device))}"
            )
        }
        recordStage("select_device")
        let result = RemoteBuddySelectAudioUnitDevice(outputUnit, device.id)
        guard result == noErr else {
            throw AudioGraphConfigurationFailure(
                status: LocalizedMessage("audio.output.select_failed", arguments: [String(result)]),
                log: "AUDIO CONFIGURE failed reason=set_current_device " +
                    "queue=audio_output elapsed_ms=\(elapsedMilliseconds()) " +
                    "target={\(CoreAudioDeviceCatalog.deviceDiagnostic(device))} " +
                    AppLogger.errorFields(domain: "os_status", code: Int(result))
            )
        }
        guard !token.isCancelled else { throw AudioEngineStartError.cancelled }

        recordStage("connect_mixer")
        guard RemoteBuddyTryConnectAudioPlayer(engine, player, sourceFormat) else {
            throw AudioEngineSafety.Failure.objectiveCException
        }
        guard !token.isCancelled else { throw AudioEngineStartError.cancelled }
        recordStage("prepare_engine")
        guard RemoteBuddyTryPrepareAudioEngine(engine) else {
            throw AudioEngineSafety.Failure.objectiveCException
        }
        guard !token.isCancelled else { throw AudioEngineStartError.cancelled }
        recordStage("start_engine")
        try AudioEngineSafety.start(engine)
        guard !token.isCancelled else { throw AudioEngineStartError.cancelled }

        return BuiltAudioGraph(engine: engine, player: player, device: device)
    }

    var isReadyForVoicePlayback: Bool {
        cachedOutputState.ready
    }

    var actualDevice: AudioDeviceInfo? {
        cachedOutputState.actualDevice
    }

    private func makeBuffer(samples: [Int16]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty else { return nil }
        guard let buffer = RemoteBuddyCreatePCMBuffer(sourceFormat, AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        for index in samples.indices {
            channel[index] = PCMNormalization.sample(samples[index])
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    func makeSilenceBuffer(frameCount: Int) -> AVAudioPCMBuffer? {
        guard frameCount > 0 else { return nil }
        guard let buffer = RemoteBuddyCreatePCMBuffer(sourceFormat, AVAudioFrameCount(frameCount)),
              let channels = buffer.floatChannelData
        else { return nil }

        let channelCount = Int(buffer.format.channelCount)
        for channelIndex in 0..<channelCount {
            channels[channelIndex].initialize(repeating: 0, count: frameCount)
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        return buffer
    }

    @discardableResult
    func enqueue(samples: [Int16], deliveryGeneration: Int = 0, isPreRoll: Bool = false) -> Bool {
        guard !samples.isEmpty else {
            logRejectedWrite(reason: "empty_samples")
            return false
        }
        guard isPlaybackReady else {
            logRejectedWrite(reason: "playback_not_ready")
            return false
        }
        guard samples.count <= (isPreRoll ? VoicePlaybackQueueCapacity.maximumPreRollSamples : VoicePlaybackQueueCapacity.maximumSamples) else {
            logRejectedWrite(reason: "oversized_batch")
            return false
        }
        let chunks = VoicePlaybackQueueCapacity.chunks(samples)
        let buffers = chunks.compactMap { makeBuffer(samples: $0) }
        guard buffers.count == chunks.count else {
            logRejectedWrite(reason: "buffer_creation_failed_or_oversized")
            return false
        }
        rejectedWriteLock.lock()
        let rejectedCount = rejectedWriteCount
        rejectedWriteCount = 0
        rejectedWriteLock.unlock()
        if rejectedCount > 0 {
            AppLogger.shared.write("AUDIO WRITE resumed rejected_count=\(rejectedCount) state={\(basicDiagnosticState())}")
        }
        playbackLock.lock()
        let generation = playbackGeneration
        let sampleCount = samples.count
        guard VoicePlaybackQueueCapacity.admits(pending: pendingVoiceSampleCount, incoming: sampleCount,
            pendingPreRoll: pendingPreRollSampleCount, isPreRoll: isPreRoll, preRollBudget: preRollSampleBudget) else {
            playbackLock.unlock()
            logRejectedWrite(reason: "queue_capacity")
            return false
        }
        let lead = startup.leadSamples(
            delivery: deliveryGeneration, playback: generation, pending: pendingVoiceSampleCount, incoming: sampleCount
        )
        pendingVoiceBufferCount += buffers.count
        pendingVoiceSampleCount += sampleCount
        pendingStartupLeadSampleCount += lead
        if isPreRoll {
            pendingPreRollSampleCount += sampleCount
            preRollSampleBudget = max(preRollSampleBudget, pendingPreRollSampleCount)
        }
        playbackCounters.scheduledBuffers += buffers.count
        playbackCounters.scheduledSamples += sampleCount
        playbackCountersByDeliveryGeneration[deliveryGeneration, default: .init()].scheduledBuffers += buffers.count
        playbackCountersByDeliveryGeneration[deliveryGeneration, default: .init()].scheduledSamples += sampleCount
        pendingByDeliveryGeneration[deliveryGeneration, default: .init()].buffers += buffers.count
        pendingByDeliveryGeneration[deliveryGeneration, default: .init()].samples += sampleCount
        playbackLock.unlock()
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.playbackLock.lock()
            let isCurrent = generation == self.playbackGeneration
            self.playbackLock.unlock()
            // A preceding stop or explicit flush already accounted for an interrupted buffer.
            guard isCurrent else { return }
            guard let player = self.player else {
                self.stopOnEngineQueue()
                return
            }
            // Keep the lead out of voice delivery counters. FIFO scheduling and
            // dataPlayedBack on the following voice buffer cover it during drain.
            if lead > 0 {
                guard let silence = self.makeSilenceBuffer(frameCount: lead),
                      AudioPlayerNodeSafety.schedule(player, buffer: silence, completion: { [weak self] _ in
                          self?.scheduledStartupLeadDidFinish(sampleCount: lead, generation: generation)
                      })
                else {
                    self.logger("AUDIO ERROR startup_schedule_failed")
                    self.stopOnEngineQueue()
                    self.notifyConfigurationChange()
                    return
                }
                self.logger("AUDIO PLAYBACK startup delivery=\(deliveryGeneration) lead_samples=\(lead) source_rate=16000")
            }
            for (chunk, buffer) in zip(chunks, buffers) {
                let scheduled = AudioPlayerNodeSafety.schedule(player, buffer: buffer) { [weak self] _ in
                    self?.scheduledVoiceBufferDidFinish(sampleCount: chunk.count, generation: generation,
                        deliveryGeneration: deliveryGeneration, isPreRoll: isPreRoll)
                }
                if !scheduled {
                    AppLogger.shared.write("AUDIO ERROR schedule_exception")
                    self.stopOnEngineQueue()
                    self.notifyConfigurationChange()
                    return
                }
            }
        }
        return true
    }

    var pendingPlaybackDuration: TimeInterval {
        playbackLock.lock()
        defer { playbackLock.unlock() }
        let sampleRate = sourceFormat.sampleRate > 0 ? sourceFormat.sampleRate : 16_000
        return Double(pendingVoiceSampleCount + pendingStartupLeadSampleCount) / sampleRate
    }

    func stop() {
        playbackLock.lock()
        nextConfigurationOperationID &+= 1
        playbackLock.unlock()
        if DispatchQueue.getSpecific(key: engineQueueKey) != nil {
            stopOnEngineQueue()
        } else if Thread.isMainThread {
            updateOutputState {
                $0.ready = false
                $0.healthy = false
                $0.engineRunning = false
                $0.playerPlaying = false
            }
            engineQueue.async { [weak self] in
                self?.stopOnEngineQueue()
            }
        } else {
            engineQueue.sync {
                stopOnEngineQueue()
            }
        }
    }

    func audibilityHealthy(for device: AudioDeviceInfo?) -> Bool {
        guard let device else { return true }
        return audibilityCache.value(for: device, at: uptime(), query: {
            !CoreAudioDeviceCatalog.virtualAudioAudibilitySnapshot(for: device).requiresAudibilityRepair
        }, changed: { [weak self] in self?.notifyConfigurationChange() })
    }

    func invalidateAudibilityCache() {
        audibilityCache.invalidate()
    }

    func stopOnEngineQueue() {
        invalidateAudibilityCache()
        updateOutputState { $0.ready = false; $0.healthy = false; $0.engineRunning = false; $0.playerPlaying = false }
        playbackLock.lock()
        let interruptedContexts = pendingVoiceBufferCount > 0 ? pendingDrainLogContexts : []
        let interruptedBuffers = pendingVoiceBufferCount
        let interruptedSamples = pendingVoiceSampleCount
        playbackCounters.interruptedBuffers += pendingVoiceBufferCount
        playbackCounters.interruptedSamples += pendingVoiceSampleCount
        recordPendingDeliveriesAsInterrupted()
        pendingVoiceBufferCount = 0
        pendingVoiceSampleCount = 0
        pendingStartupLeadSampleCount = 0
        pendingPreRollSampleCount = 0
        preRollSampleBudget = 0
        playbackGeneration &+= 1
        pendingDrainLogContexts.removeAll()
        // Same contract as flushPlayer: stopping answers the drain waiter exactly
        // once, after the teardown below, instead of dropping it with the
        // generation bump.
        let interruptedDrains = drainRequests
        drainRequests.removeAll(keepingCapacity: true)
        drainGeneration &+= 1
        playbackLock.unlock()
        for context in interruptedContexts {
            AppLogger.shared.write("AUDIO PLAYBACK interrupted \(context)")
        }
        detachAudioGraph().stop()
        updateOutputState {
            $0.selectedDevice = nil
            $0.actualDevice = nil
            $0.ready = false
            $0.healthy = false
            $0.engineRunning = false
            $0.playerPlaying = false
        }
        drainReporter.complete(
            interruptedDrains,
            outcome: .forced,
            phase: "completed",
            result: "forced",
            reason: "output_stop",
            pendingBuffers: 0,
            pendingSamples: 0,
            interruptedBuffers: interruptedBuffers,
            interruptedSamples: interruptedSamples
        )
    }

    private func detachAudioGraph() -> DetachedAudioGraph {
        removeEngineConfigurationObserver()
        let graph = DetachedAudioGraph(engine: engine, player: player)
        engine = nil
        player = nil
        return graph
    }

    private func observeConfigurationChanges(for engine: AVAudioEngine) {
        engineConfigurationGeneration &+= 1
        let generation = engineConfigurationGeneration
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            self?.engineQueue.async { [weak self, weak engine] in
                guard let self,
                      let engine,
                      self.engine === engine,
                      self.engineConfigurationGeneration == generation
                else { return }
                self.refreshOutputStateOnEngineQueue()
                self.logger(
                    "AUDIO ENGINE configuration_changed generation=\(generation) " +
                        "phase=observed result=pending queue=audio_output"
                )
                self.notifyConfigurationChange()
            }
        }
    }

    private func removeEngineConfigurationObserver() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        engineConfigurationGeneration &+= 1
    }

    private var isPlaybackReady: Bool {
        let state = cachedOutputState
        return state.ready && VirtualAudioHealthPolicy.isPlaybackReady(
            hasSelectedDevice: state.selectedDevice != nil,
            engineRunning: state.engineRunning,
            playerPlaying: state.playerPlaying
        )
    }

    private func refreshOutputStateOnEngineQueue() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        let selected = selectedDevice
        let actual = currentOutputDevice()
        let running = engine?.isRunning == true
        let playing = player?.isPlaying == true
        let audibility = CoreAudioDeviceCatalog.virtualAudioAudibilitySnapshot(for: selected)
        if let selected {
            audibilityCache.record(!audibility.requiresAudibilityRepair, for: selected, at: uptime())
        }
        let route = CoreAudioDeviceCatalog.routeDiagnostic()
        let healthy = VirtualAudioHealthPolicy.isConfigurationHealthy(
            hasSelectedDevice: selected != nil,
            engineRunning: running,
            playerPlaying: playing,
            boundToSelectedDevice: selected?.id == actual?.id
        ) && !audibility.requiresAudibilityRepair
        updateOutputState {
            $0.actualDevice = actual
            $0.engineRunning = running
            $0.playerPlaying = playing
            $0.ready = healthy
            $0.healthy = healthy
            $0.route = route
        }
    }

    private func currentOutputDevice() -> AudioDeviceInfo? {
        guard let engine, let outputUnit = RemoteBuddyAudioEngineOutputUnit(engine) else { return nil }
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        guard RemoteBuddyReadAudioUnitDevice(outputUnit, &deviceID) else { return nil }
        return CoreAudioDeviceCatalog.deviceInfo(for: deviceID)
    }

    private func logRejectedWrite(reason: String) {
        rejectedWriteLock.lock()
        rejectedWriteCount += 1
        let count = rejectedWriteCount
        let now = uptime()
        let shouldLog = now - lastRejectedWriteLogUptime >= 1
        if shouldLog { lastRejectedWriteLogUptime = now }
        rejectedWriteLock.unlock()
        guard shouldLog else { return }
        AppLogger.shared.write(
            "AUDIO WRITE rejected count=\(count) reason=\(reason) " +
                "state={\(diagnosticState())}"
        )
    }

#if DEBUG
    func simulateReadyForTesting(device: AudioDeviceInfo) {
        updateOutputState {
            $0.selectedDevice = device
            $0.actualDevice = device
            $0.engineRunning = true
            $0.playerPlaying = true
            $0.ready = true
            $0.healthy = true
        }
        audibilityCache.record(true, for: device, at: uptime())
    }
#endif
}
