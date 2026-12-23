import Foundation

/// An explicitly armed, in-memory lease. A transport stream is not a dictation session.
@MainActor
final class WarmMicrophone {
    private weak var model: BridgeAppModel?
    private(set) weak var bridge: BluetoothRemoteBridge?
    let profileID: UUID
    private var expiry: ScheduledOperation?
    private var segment: ScheduledOperation?
    private var inputLimit: ScheduledOperation?
    private var leaseDeadline: TimeInterval = 0
    private var refreshAt: TimeInterval = 0
    private enum Transport { case opening, streaming, closing, settling }
    private var transport = Transport.opening
    private var segmentID = UUID()
    private var physicalSession: UInt8?
    private(set) var inputID: UUID?
    // Latency and gap metrics for the current input, measured on audio that is actually used.
    var log: (String) -> Void = { AppLogger.shared.write($0) }
    private var inputStartedAt: TimeInterval = 0
    private var lastDecodedAt: TimeInterval?
    private var stoppedSinceAudio = false
    private var routedLogged = false
    private var startedDuringReopen = false
    private var closeFallbackArmed = false
    /// Replacements forced by a stop or a stall since the last audio packet.
    private var reopensWithoutAudio = 0
    private static let maximumReopensWithoutAudio = 5

    init(model: BridgeAppModel, bridge: BluetoothRemoteBridge, profileID: UUID) {
        self.model = model
        self.bridge = bridge
        self.profileID = profileID
    }

    private func renew() {
        guard let bridge else { return }
        let duration = VoiceAutoStopDuration.thirtyMinutes.timeInterval
        leaseDeadline = bridge.nowUptime() + duration
        expiry?.cancel()
        let deadline = leaseDeadline
        expiry = bridge.scheduleMicrophoneClose(duration) { [weak self] in
            guard let self, self.leaseDeadline == deadline else { return }
            self.stop(reason: "expired")
        }
    }

    func start() {
        renew()
        open()
    }

    private func scheduleSegment(_ delay: TimeInterval, action: @escaping (WarmMicrophone) -> Void) {
        segment?.cancel()
        segmentID = UUID()
        let id = segmentID
        segment = bridge?.scheduleMicrophoneClose(delay) { [weak self] in
            guard let self, self.segmentID == id, self.bridge?.warmMic === self else { return }
            action(self)
        }
    }

    private func open() {
        guard let bridge, bridge.warmMic === self, let model, model.warmMic === self,
              model.started, !model.isTerminating, !model.audio.suspensionState.isSuspended,
              model.settings.showStatusBarIcon, model.selectedBluetoothBridge === bridge,
              bridge.lifecycle.isReady, bridge.nowUptime() < leaseDeadline,
              bridge.requestMicrophoneOpen() else {
            stop(reason: "open_failed")
            return
        }
        AppLogger.shared.write("REM MIC opening")
        transport = .opening
        scheduleSegment(G9N9NSmartToggleState.reopenTimeout) { session in
            if session.transport == .opening { session.stop(reason: "open_timeout") }
        }
    }

    /// Only a physical start (03), never a host-open answer (00), can switch input on.
    func receivedStart(physical: Bool, session: UInt8) {
        guard let bridge else { return }
        if transport == .closing || transport == .settling {
            if physical, physicalSession != session {
                physicalSession = session
                _ = toggleInput()
            }
            return
        }
        bridge.sessionID = session
        bridge.hostOpenedStream = !physical
        bridge.activeStreamSessionID = session
        if !bridge.streaming {
            bridge.startStreaming(initiatedByPhysicalPress: false)
            transport = .streaming
            segment?.cancel()
            refreshAt = bridge.nowUptime() + 50
            scheduleRefresh()
            AppLogger.shared.write("REM MIC transport_ready")
        } else {
            // Physical AUDIO_START can change the session ID without starting a new stream.
            bridge.scheduleAudioStallWatchdog()
        }
        guard physical, physicalSession != session else { return }
        physicalSession = session
        _ = toggleInput()
    }

    @discardableResult
    func toggleInput() -> Bool {
        guard let bridge, let model, bridge.warmMic === self, model.warmMic === self else { return false }
        if inputID != nil {
            finishInput()
            scheduleRefresh()
            return true
        }
        guard model.canAcceptNewVoiceSession(), !model.isVoiceConfigurationBusy,
              bridge.nowUptime() < leaseDeadline, bridge.lifecycle.isReady,
              model.selectedBluetoothBridge === bridge, model.settings.showStatusBarIcon,
              model.currentPermissionSnapshot().canMonitor else { return false }
        renew()
        inputID = UUID()
        inputStartedAt = bridge.nowUptime()
        lastDecodedAt = nil
        stoppedSinceAudio = false
        routedLogged = false
        startedDuringReopen = transport != .streaming
        bridge.voiceStartNotified = true
        model.bluetoothBridgeDidStartVoice(bridge)
        // A synchronous failure already dropped this input through inputFailed; keep standby.
        if inputID == nil { return false }
        guard model.voiceSession.isActive, model.voiceSession.activeDeviceIdentifier == bridge.deviceIdentifier,
              model.warmMic === self, bridge.warmMic === self else {
            stop(reason: "input_rejected")
            return false
        }
        let id = inputID
        inputLimit = bridge.scheduleMicrophoneClose(model.settings.voiceAutoStopDuration.timeInterval) { [weak self] in
            guard let self, self.inputID == id else { return }
            self.finishInput()
            self.scheduleRefresh()
        }
        scheduleRefresh()
        AppLogger.shared.write("REM MIC input_started lease_minutes=30")
        return true
    }

    private func finishInput() {
        guard inputID != nil, let bridge else { return }
        // A hole that is still open when the input ends has no later batch to report it.
        let silent = milliseconds(since: lastDecodedAt ?? inputStartedAt)
        if silent > 100 {
            log("REM MIC input_end_silent_ms=\(silent) had_audio=\(lastDecodedAt != nil) " +
                "after_stop=\(stoppedSinceAudio)")
        }
        inputID = nil
        inputLimit?.cancel()
        bridge.voiceStartNotified = false
        bridge.lastVoiceStopReason = .localStop
        bridge.lastVoiceStopAt = bridge.nowUptime()
        model?.bluetoothBridgeDidStopVoice(bridge)
        AppLogger.shared.write("REM MIC input_stopped")
    }

    private func milliseconds(since start: TimeInterval) -> Int {
        guard let bridge else { return 0 }
        return Int(((bridge.nowUptime() - start) * 1_000).rounded())
    }

    /// Decoded audio belonging to the current input, before routing.
    func noteDecodedAudio() {
        guard inputID != nil, let bridge else { return }
        if let lastDecodedAt {
            let gap = milliseconds(since: lastDecodedAt)
            if stoppedSinceAudio {
                log("REM MIC reopen_gap_ms=\(gap)")
            } else if gap > 100 {
                log("REM MIC decoded_gap_ms=\(gap)")
            }
        } else {
            log("REM MIC first_audio_ms=\(milliseconds(since: inputStartedAt)) after_stop=\(stoppedSinceAudio) " +
                "started_during_reopen=\(startedDuringReopen)")
        }
        lastDecodedAt = bridge.nowUptime()
        stoppedSinceAudio = false
    }

    /// First batch handed to the tap session (which may still drop it) or queued for output.
    /// Absent when the input ends before the output is ready.
    func noteRoutedAudio(viaTap: Bool) {
        guard inputID != nil, !routedLogged else { return }
        routedLogged = true
        log("REM MIC first_route_ms=\(milliseconds(since: inputStartedAt)) via=\(viaTap ? "tap" : "output")")
    }

    // 0x011B ignores MIC_EXTEND and silently stops near 60 s. Rotate at 50 s while idle; during
    // input wait until 55 s, because a short gap is better than a stream that dies.
    private func scheduleRefresh() {
        guard let bridge, transport == .streaming else { return }
        let deadline = inputID == nil ? refreshAt : refreshAt + 5
        scheduleSegment(max(0, deadline - bridge.nowUptime())) { session in
            guard let bridge = session.bridge, session.transport == .streaming else { return }
            session.transport = .closing
            if !bridge.requestMicrophoneClose() { session.stop(reason: "rotation_failed") }
        }
    }

    func receivedStop(reason: BluetoothVoiceStopReason) {
        guard let bridge, transport != .settling else { return }
        physicalSession = nil
        if inputID != nil { stoppedSinceAudio = true }
        // While our MIC_CLOSE is in flight a 00 02 is not its ack. Give the 00 00 time to arrive,
        // or it would later tear down the replacement stream.
        if transport == .closing, reason == .remoteNotification {
            // Armed once per close: repeated 00 02 must not keep pushing it back.
            if !closeFallbackArmed {
                closeFallbackArmed = true
                scheduleSegment(0.5) { $0.receivedStop(reason: .localStop) }
            }
            return
        }
        closeFallbackArmed = false
        bridge.cancelStreamStopWatchdog()
        bridge.cancelAudioStallWatchdog()
        bridge.clearHostMicrophoneOpenRequest()
        bridge.microphoneOpened = false
        bridge.hostOpenedStream = false
        bridge.activeStreamSessionID = nil
        bridge.audioDecoder.reset()
        // Release of the voice button, or any other button, stops the stream. Keep the lease.
        guard reason == .localStop || reason == .remoteNotification || reason == .closeUnacknowledged else {
            stop(reason: reason.rawValue)
            return
        }
        // Rotation and stall recovery arrive as .closing and are not counted here.
        if transport != .closing, !countReopenWithoutAudio() { return }
        transport = .settling
        scheduleSegment(G9N9NSmartToggleState.reopenSettleDelay) { $0.open() }
    }

    /// No audio arrived for a while: replace the stream instead of giving up the lease.
    /// The stall watchdog has already written `MIC_CLOSE`; reopen only on its `AUDIO_STOP` (or
    /// the stream stop watchdog), so a late ack cannot tear down the replacement stream.
    func recoverFromStall() {
        guard transport != .settling, countReopenWithoutAudio() else { return }
        AppLogger.shared.write("REM MIC stalled action=reopen")
        segment?.cancel()
        transport = .closing
    }

    private func countReopenWithoutAudio() -> Bool {
        reopensWithoutAudio += 1
        guard reopensWithoutAudio <= Self.maximumReopensWithoutAudio else {
            stop(reason: "no_audio")
            return false
        }
        return true
    }

    /// Tail packets of a stream that is being closed do not prove the replacement works.
    func noteAudioPacket() {
        if transport == .streaming { reopensWithoutAudio = 0 }
    }

    /// The app already tore this input down (output or voice key failure). Stay in standby.
    func inputFailed() {
        guard inputID != nil else { return }
        inputID = nil
        inputLimit?.cancel()
        bridge?.voiceStartNotified = false
        AppLogger.shared.write("REM MIC input_failed")
        scheduleRefresh()
    }

    func stop(reason: String) {
        guard let model, model.warmMic === self else { return }
        expiry?.cancel()
        segment?.cancel()
        inputLimit?.cancel()
        model.warmMic = nil
        bridge?.lastAudioPacketAt = nil
        if let bridge, bridge.warmMic === self {
            bridge.requiresExplicitVoiceStart = true
            bridge.warmMic = nil
            let openInFlight = bridge.hostMicrophoneOpenSentAt != nil
            if transport != .closing && !bridge.localMicrophoneCloseRequested { _ = bridge.requestMicrophoneClose() }
            // A late answer to that MIC_OPEN must not start an ordinary voice session.
            if openInFlight { bridge.cancelledMicrophoneOpenAt = bridge.nowUptime() }
            bridge.cancelAudioStallWatchdog()
            bridge.cancelStreamStopWatchdog()
            bridge.cancelMicrophoneOpenFallback()
            bridge.audioDecoder.reset()
            bridge.activeStreamSessionID = nil
            finishInput()
        }
        AppLogger.shared.write("REM MIC stopped reason=\(reason)")
    }
}

extension BridgeAppModel {
    @discardableResult
    func startWarmMic(for profileID: UUID) -> Bool {
        guard started, !isTerminating, !audio.suspensionState.isSuspended,
              warmMic == nil, !isVoiceConfigurationBusy, !longRecordingRequested,
              longRecordingBridge == nil, settings.showStatusBarIcon,
              settings.selectedRemoteProfileID == profileID, let bridge = selectedBluetoothBridge,
              bridge.identifiedModel == .chromecastVoiceRemote, bridge.deviceInformation.hidVersion == 0x011B,
              bridge.lifecycle.isReady, !bridge.isMicrophoneOpen, !bridge.isMicrophoneClosePending,
              currentPermissionSnapshot().canMonitor else { return false }
        let session = WarmMicrophone(model: self, bridge: bridge, profileID: profileID)
        warmMic = session
        bridge.warmMic = session
        session.start()
        return warmMic === session
    }
}
