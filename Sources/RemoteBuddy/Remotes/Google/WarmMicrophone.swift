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
        let pressedDuringStream = physical && bridge.streaming && physicalSession != session
        // A host answer ends the press: the next one may reuse the same session id.
        if !physical { physicalSession = nil }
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
        // The firmware stops a press-to-talk stream on release. Asking for the stream again while
        // the button is down is meant to make it host-owned. Unverified on hardware; if the stop
        // still arrives, receivedStop reopens.
        if pressedDuringStream { bridge.reclaimMicrophoneStream() }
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
        bridge.voiceStartNotified = true
        model.bluetoothBridgeDidStartVoice(bridge)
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
        inputID = nil
        inputLimit?.cancel()
        bridge.voiceStartNotified = false
        bridge.lastVoiceStopReason = .localStop
        bridge.lastVoiceStopAt = bridge.nowUptime()
        model?.bluetoothBridgeDidStopVoice(bridge)
        AppLogger.shared.write("REM MIC input_stopped")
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
        transport = .settling
        scheduleSegment(G9N9NSmartToggleState.reopenSettleDelay) { $0.open() }
    }

    /// No audio arrived for a while: replace the stream instead of giving up the lease.
    func recoverFromStall() {
        guard transport != .settling else { return }
        AppLogger.shared.write("REM MIC stalled action=reopen")
        transport = .closing
        receivedStop(reason: .localStop)
    }

    func stop(reason: String) {
        guard let model, model.warmMic === self else { return }
        expiry?.cancel()
        segment?.cancel()
        inputLimit?.cancel()
        model.warmMic = nil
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
