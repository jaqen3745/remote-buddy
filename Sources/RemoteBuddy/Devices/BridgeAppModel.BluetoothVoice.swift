import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

extension BridgeAppModel {
    func bluetoothBridgeDeviceNameDidChange(_ bridge: BluetoothRemoteBridge) {
        guard connections.bridges.values.contains(where: { $0 === bridge }) else { return }
        refreshRemoteDeviceNames(reason: .peripheralEvent)
    }

    private func cancelPendingBluetoothVoiceStart(for identifier: UUID) {
        guard voiceSession.pendingStart.cancel(ifOwnedBy: identifier) else { return }
        voiceSession.stopRequested = false
    }

    func bluetoothBridgeDidStartVoice(_ bridge: BluetoothRemoteBridge) {
        if let warmMic, warmMic.bridge !== bridge { warmMic.stop(reason: "other_remote") }
        guard let identifier = bridge.deviceIdentifier else { return }
        let voiceProfile = settings.profileID(forBluetoothIdentifier: identifier)
            .flatMap { id in settings.remoteDeviceProfiles.first { $0.id == id } }
        if let source = Self.commonPhraseVoiceKeySource(profile: voiceProfile, longRecordingRequested: longRecordingRequested),
           commonPhrases.closeForVoiceKey(source: source) {
            _ = bridge.requestMicrophoneClose()
            AppLogger.shared.write("ATVV STREAM rejected reason=common_phrase_panel_closed")
            return
        }
        if longRecordingRequested, longRecordingBridge !== bridge {
            _ = bridge.requestMicrophoneClose()
            AppLogger.shared.write("ATVV STREAM rejected_busy reason=long_recording_owner")
            return
        }
        guard canAcceptNewVoiceSession() else {
            _ = bridge.requestMicrophoneClose()
            AppLogger.shared.write("ATVV STREAM rejected_busy reason=other_voice_source")
            return
        }
        if let pendingIdentifier = voiceSession.pendingStart.identifier,
           pendingIdentifier != identifier {
            _ = bridge.requestMicrophoneClose()
            cancelPendingBluetoothVoiceStart(for: identifier)
            AppLogger.shared.write("ATVV STREAM rejected_busy reason=pending_start")
            return
        }
        let outputReadyAtStart = audio.output.isReadyForVoicePlayback
        if !outputReadyAtStart {
            let shouldStartConfiguration = voiceSession.pendingStart.identifier == nil
            if shouldStartConfiguration {
                voiceSession.pendingStart.begin(for: identifier)
            }
        }
        if identifier == voiceSession.activeDeviceIdentifier, voiceSession.isActive {
            if voiceSession.pendingStart.identifier == identifier, voiceSession.stopRequested {
                // Fast release-and-repress while virtual audio output is still configuring:
                // clear the pending stop and re-arm the buffer via `begin()` so stale frames
                // from the finished press are discarded while keeping `isWaiting = true` and
                // preserving `operationID` for the new press's opening audio.
                voiceSession.stopRequested = false
                voiceSession.pendingStart.audio.begin()
                AppLogger.shared.write("ATVV STREAM handoff_repress_during_pending_start")
                return
            }
            if outputReadyAtStart {
                cancelPendingBluetoothVoiceStart(for: identifier)
            }
            AppLogger.shared.write("ATVV STREAM ignored_duplicate_start")

            return
        }
        let isRC003Continuation = rc003VoiceExtension.isEnabled &&
            rc003VoiceExtension.isActive &&
            rc003VoiceExtension.isAwaitingReopen &&
            rc003VoiceExtension.bridge === bridge
        let isSmartToggleContinuation = smartToggle.isAwaitingReopen &&
            smartToggle.ownerBridgeID == identifier &&
            smartToggle.bridge === bridge
        if let smartToggleOwner = smartToggle.ownerBridgeID,
           smartToggleOwner != identifier {
            _ = bridge.requestMicrophoneClose()
            cancelPendingBluetoothVoiceStart(for: identifier)
            AppLogger.shared.write("ATVV STREAM rejected_busy reason=smart_toggle_owner")
            return
        }
        if let activeIdentifier = voiceSession.activeDeviceIdentifier,
           activeIdentifier != identifier {
            _ = bridge.requestMicrophoneClose()
            cancelPendingBluetoothVoiceStart(for: identifier)
            AppLogger.shared.write("ATVV STREAM rejected_busy")

            return
        }
        let profileID = activateRemoteProfile(for: bridge)
        let currentPermissionSnapshot = self.currentPermissionSnapshot()
        let expectedPowerKeySuppression = currentPermissionSnapshot.canMonitor
        let neutralizeVoiceKey = shouldNeutralizeNativeVoiceKey
        let requiresT1VoiceKeySuppression = bridge.identifiedModel?.isT1Remote == true
        let hasHardwareVoiceKey = RemoteCatalog
            .descriptor(for: bridge.identifiedModel ?? .unknown)
            .hasHardwareVoiceKey
        let currentServicesMatchDesiredMapping = voiceFunctionMapper
            .refreshAppliedMappingsValidity(
                expectedPowerKeySuppression: expectedPowerKeySuppression,
                expectedVoiceKeyNeutralization: neutralizeVoiceKey,
                requiresT1VoiceKeySuppression: requiresT1VoiceKeySuppression
            )
        let activeTarget = (isSmartToggleContinuation || isRC003Continuation)
            ? (voiceSession.activeVoiceTarget ?? resolveVoiceTargetForCurrentFrontmost())
            : resolveVoiceTargetForCurrentFrontmost()
        AppLogger.shared.write("VOICE TARGET resolved=\(activeTarget.diagnosticDescription)")
        let reapplyMappings = Self.shouldReapplyHIDSettingsBeforeVoiceStart(
            mode: settings.effectiveVoiceKeyMode,
            tapModeEnabled: settings.effectiveVoiceTapModeEnabled,
            requiresOrderedFn: requiresOrderedVoiceFn,
            hasHardwareVoiceKey: hasHardwareVoiceKey,
            hasMatchingHIDServices: voiceFunctionMapper.hasMatchingServices,
            isVoiceKeyNeutralized: voiceFunctionMapper.isVoiceKeyNeutralized,
            currentServicesMatchDesiredMapping: currentServicesMatchDesiredMapping,
            tapSessionEnabled: voiceTapSession.isEnabled,
            monitoringInterrupted: hidMonitoringInterrupted,
            monitoringConfigurationApplied: appliedHIDMonitoringConfiguration != nil,
            appliedPermissionSnapshot: appliedHIDPermissionSnapshot,
            currentPermissionSnapshot: currentPermissionSnapshot,
            requiresT1VoiceKeySuppression: requiresT1VoiceKeySuppression,
            nativeVoiceTapEnabled: settings.hasAnyEnabledNativeVoiceToggleIntegration
        )
        AppLogger.shared.write("VOICE START mapping_check current_matches=\(currentServicesMatchDesiredMapping) " +
            "matching_services_present=\(voiceFunctionMapper.hasMatchingServices) neutralized=\(voiceFunctionMapper.isVoiceKeyNeutralized) " +
            "reapply=\(reapplyMappings)")
        if reapplyMappings {
            applyHIDSettings(allowVoiceKeyModeFallback: false)
        } else if !voiceFunctionMapper.hasMatchingServices {
            scheduleHIDMappingRecoveryIfNeeded()
        }
        guard Self.canStartBluetoothVoice(
            mode: settings.effectiveVoiceKeyMode,
            voiceTapModeEnabled: activeTarget.usesTapMode || settings.effectiveVoiceTapModeEnabled,
            isVoiceKeyNeutralized: voiceFunctionMapper.isVoiceKeyNeutralized,
            hasHardwareVoiceKey: hasHardwareVoiceKey,
            accessibilityGranted: currentPermissionSnapshot.accessibilityGranted,
            requiresOrderedFn: requiresOrderedVoiceFn,
            nativeVoiceMappingIsValid: !requiresT1VoiceKeySuppression || voiceFunctionMapper.refreshAppliedMappingsValidity(
                expectedPowerKeySuppression: expectedPowerKeySuppression,
                expectedVoiceKeyNeutralization: neutralizeVoiceKey,
                requiresT1VoiceKeySuppression: true
            )
        ) else {
            _ = bridge.requestMicrophoneClose()
            cancelPendingBluetoothVoiceStart(for: identifier)
            AppLogger.shared.write(
                "ATVV STREAM rejected reason=voice_key_not_neutralized " +
                    "mode=\(settings.effectiveVoiceKeyMode.rawValue)"
            )

            return
        }
        if outputReadyAtStart {
            guard ensureVirtualAudioOutputReady(reason: "bluetooth_voice_start") else {
                _ = bridge.requestMicrophoneClose()
                cancelPendingBluetoothVoiceStart(for: identifier)
                AppLogger.shared.write("ATVV STREAM rejected_audio_output")

                return
            }
        }
        let pendingStartAudio: [Int16]
        if outputReadyAtStart, voiceSession.pendingStart.identifier == identifier {
            pendingStartAudio = voiceSession.pendingStart.drain()
        } else {
            pendingStartAudio = []
        }
        let isSmartToggleEligible = bridge.warmMic == nil && !isSmartToggleContinuation &&
            !longRecordingRequested &&
            bridge.lastVoiceStartIsPhysicalPress &&
            bridge.identifiedModel.map { RemoteCatalog.descriptor(for: $0).supportsSmartToggleVoiceButton } == true &&
            settings.voiceButtonMode(for: profileID) == .smartToggle
        voiceSession.begin(deviceIdentifier: identifier, voiceTarget: activeTarget)
        if isSmartToggleEligible {
            let pressStartedAt = bridge.lastVoiceStartAt ?? bridge.nowUptime()
            smartToggle.state.beginPhysicalPress(bridgeID: identifier, at: pressStartedAt)
            smartToggle.bridge = bridge
        }
        updateVoiceKeyState(
            streaming: true,
            forceSoftware: activeTarget.isAppNative
                || requiresOrderedVoiceFn
                || (bridge.identifiedModel?.isATVVRemote == true && !activeTarget.usesTapMode),
            completion: { [self] activated in
            guard activated else {
                if smartToggle.ownerBridgeID == identifier {
                    clearG9N9NSmartToggleState(reason: "voice_key_rejected")
                }
                // While warm, the warm mic alone decides what happens to the stream.
                if let warmMic = bridge.warmMic { warmMic.inputFailed() }
                else { _ = bridge.requestMicrophoneClose() }
                voiceSession.isActive = false
                voiceSession.activeDeviceIdentifier = nil
                voiceSession.clearActiveVoiceTarget()
                voiceSession.pendingStart.cancel()
                voiceSession.stopRequested = false
                AppLogger.shared.write(
                    "ATVV STREAM rejected reason=voice_key target=\(activeTarget.diagnosticDescription)"
                )

                return
            }
            let model = profileID
                .flatMap { id in settings.remoteDeviceProfiles.first(where: { $0.id == id })?.model }
                ?? .unknown
            voiceSession.bluetoothVoiceTraceCounter &+= 1
            voiceSession.activeBluetoothVoiceTraceID = voiceSession.bluetoothVoiceTraceCounter
            voiceSession.bluetoothVoiceTraceStartedAt = Date()
            voiceSession.bluetoothVoiceTraceModel = model
            voiceSession.bluetoothVoiceDecodedBatchCount = 0
            voiceSession.bluetoothVoiceDecodedSampleCount = 0
            resetCurrentVoiceSampleReceipt()
            voiceSession.bluetoothVoiceEnqueueFailureCount = 0
            voiceSession.bluetoothVoiceTraceRoute = "none"
            voiceSession.bluetoothVoiceTailDiagnostics.reset()
            AppLogger.shared.write(
                "ATVV STREAM accepted trace=\(voiceSession.bluetoothVoiceTraceCounter) model=\(model.rawValue)"
            )

            cancelVirtualAudioReleaseIfPending(trigger: "bluetooth_voice_start")
            voiceSilenceNoticeController.dismiss(reason: "new_voice_session")
            if longRecordingRequested, longRecordingBridge === bridge {
                longRecordingOpenTimer?.cancel()
                longRecordingOpenTimer = nil
                AppLogger.shared.write("LONG RECORDING started")
            }
            if isRC003Continuation {
                rc003VoiceExtension.isAwaitingReopen = false
                rc003VoiceExtension.didReceiveAudio = false
                rc003VoiceExtension.openTimer?.cancel()
                rc003VoiceExtension.openTimer = nil
                AppLogger.shared.write(
                    "RC003 EXTENSION physical_segment_reopened trace=\(voiceSession.activeBluetoothVoiceTraceID ?? 0)"
                )
            } else if isSmartToggleContinuation {
                if smartToggle.state.enterHandsFreeActive(bridgeID: identifier) != nil {
                    smartToggle.cancelSegmentTimers()
                    scheduleG9N9NSmartToggleDeadline(sessionGeneration: smartToggle.sessionGeneration)
                    startVoiceSilenceNoticeMonitoring(sessionGeneration: smartToggle.sessionGeneration)
                }
                AppLogger.shared.write(
                    "G9N9N SMART_TOGGLE reopened trace=\(voiceSession.activeBluetoothVoiceTraceID ?? 0)"
                )
            } else {
                if activeTarget.usesTapMode, voiceTapSession.isEnabled {
                    _ = voiceTapSession.startVoice(target: activeTarget)
                }
                beginVoiceSessionIfNeeded()
                if rc003VoiceExtension.isEnabled, !(bridge.identifiedModel?.isATVVRemote == true) {
                    rc003VoiceExtension.isActive = true
                    rc003VoiceExtension.isAwaitingReopen = false
                    rc003VoiceExtension.didReceiveAudio = false
                    rc003VoiceExtension.bridge = bridge
                    rc003VoiceExtension.generation &+= 1
                    scheduleRC003VoiceExtensionDeadline(
                        generation: rc003VoiceExtension.generation
                    )
                    AppLogger.shared.write(
                        "RC003 EXTENSION test_started max_duration_s=\(Int(RC003VoiceExtensionController.maximumDuration))"
                    )
                }
            }
            if !outputReadyAtStart {
                guard let operationID = voiceSession.pendingStart.operationID else { return }
                AppLogger.shared.write(
                    "SYSTEM AUDIO voice_start_recovery configured=pending " +
                        "suspended=\(audio.suspensionState.isSuspended) " +
                        "reasons=\(audio.suspensionState.diagnostic)"
                )
                ensureVirtualAudioOutputReady(reason: "bluetooth_voice_start") { [weak self, weak bridge] ready in
                    guard let self, self.started,
                          self.voiceSession.pendingStart.matches(
                            identifier: identifier, operationID: operationID
                          ) else { return }
                    guard let bridge else {
                        self.voiceSession.pendingStart.cancel(ifOwnedBy: identifier)
                        self.voiceSession.stopRequested = false
                        self.releaseVirtualAudioOutputIfUnused(reason: "bluetooth_source_released")
                        return
                    }
                    let stopRequested = self.voiceSession.stopRequested
                    let deferredStop = self.voiceSession.deferredVoiceStop
                    self.voiceSession.stopRequested = false
                    let bufferedAudio = self.voiceSession.pendingStart.drain()
                    guard ready else {
                        self.voiceSession.pendingStart.audio.cancel()
                        if self.smartToggle.ownerBridgeID == identifier {
                            self.clearG9N9NSmartToggleState(reason: "audio_output_rejected")
                        }
                        // While warm, the warm mic alone decides what happens to the stream.
                        if let warmMic = bridge.warmMic { warmMic.inputFailed() }
                        else { _ = bridge.requestMicrophoneClose() }
                        AppLogger.shared.write("ATVV STREAM rejected_audio_output")
                        self.bluetoothBridgeDidStopVoice(bridge)
                        return
                    }
                    if !bufferedAudio.isEmpty {
                        AppLogger.shared.write(
                            "ATVV AUDIO flush_after_configuration samples=\(bufferedAudio.count)"
                        )
                        self.routeBluetoothVoiceSamples(
                            bufferedAudio,
                            from: bridge,
                            identifier: identifier, isPreRoll: true
                        )
                    }
                    self.flushPendingCommandVoiceAudio(for: bridge)
                    if stopRequested {
                        self.bluetoothBridgeDidStopVoice(bridge, stop: deferredStop ?? BluetoothVoiceStop(bridge))
                    } else if self.smartToggle.state.isAwaitingReopenWithPendingPreparationRelease,
                              self.smartToggle.ownerBridgeID == identifier {
                        self.enterG9N9NSmartToggleAwaitingReopen(bridge: bridge, identifier: identifier)
                    }
                }
            }
            if !pendingStartAudio.isEmpty {
                AppLogger.shared.write(
                    "ATVV AUDIO flush_after_configuration samples=\(pendingStartAudio.count)"
                )
                routeBluetoothVoiceSamples(
                    pendingStartAudio,
                    from: bridge,
                    identifier: identifier, isPreRoll: true
                )
            }
            if outputReadyAtStart {
                flushPendingCommandVoiceAudio(for: bridge)
                if smartToggle.state.isAwaitingReopenWithPendingPreparationRelease,
                   smartToggle.ownerBridgeID == identifier {
                    enterG9N9NSmartToggleAwaitingReopen(bridge: bridge, identifier: identifier)
                }
            }
        })
    }

    private var hasReceivedAudioInCurrentBluetoothPress: Bool {
        voiceSession.bluetoothVoiceDecodedSampleCount > 0 ||
            voiceSession.pendingStart.audio.bufferedSampleCount > 0 ||
            voiceSession.commandAudio.bufferedSampleCount > 0
    }

    private func supportsDelayedZeroAudioShortTap(for bridge: BluetoothRemoteBridge) -> Bool {
        bridge.deviceInformation.hidVersion == 0x011B
    }



    func bluetoothBridgeDidStopVoice(_ bridge: BluetoothRemoteBridge) {
        bluetoothBridgeDidStopVoice(bridge, stop: BluetoothVoiceStop(bridge))
    }

    func bluetoothBridgeDidStopVoice(_ bridge: BluetoothRemoteBridge, stop: BluetoothVoiceStop) {
        defer {
            if pendingTemporaryVoiceShortcut != nil {
                // The bridge may still report pending work until its stop callback returns.
                DispatchQueue.main.async { [weak self] in self?.flushPendingVoiceToolMappingRefresh() }
            }
        }
        guard let identifier = bridge.deviceIdentifier else { return }
        if (identifier == voiceSession.activeDeviceIdentifier && voiceKeyActivationInProgress) ||
            voiceSession.pendingStart.identifier == identifier {
            if smartToggle.state.recordShortReleaseDuringPreparation(
                bridgeID: identifier,
                stopReason: stop.reason,
                localCloseRequested: stop.localCloseRequested,
                hasReceivedAudio: hasReceivedAudioInCurrentBluetoothPress,
                allowsDelayedZeroAudioShortTap: supportsDelayedZeroAudioShortTap(for: bridge),
                at: stop.at
            ) {
                AppLogger.shared.write("G9N9N SMART_TOGGLE short_release_during_preparation")
                return
            }
            if smartToggle.ownerBridgeID == identifier {
                clearG9N9NSmartToggleState(reason: "stop_during_preparation")
            }
        }
        if identifier == voiceSession.activeDeviceIdentifier, voiceKeyActivationInProgress {
            _ = releaseVoiceKeyIfNeeded(forceSoftware: true)
            return
        }
        if voiceSession.pendingStart.identifier == identifier,
           voiceSession.activeDeviceIdentifier == nil {
            voiceSession.pendingStart.cancel()
            voiceSession.stopRequested = false
            AppLogger.shared.write("ATVV STREAM stop_before_audio_ready result=cancelled")
            return
        }
        if voiceSession.pendingStart.identifier == identifier {
            voiceSession.deferredVoiceStop = stop
            voiceSession.stopRequested = true
            AppLogger.shared.write(
                "ATVV STREAM stop_deferred_until_audio_ready result=pending_tail " +
                    "pending_samples=\(voiceSession.pendingStart.audio.bufferedSampleCount)"
            )
            return
        }
        guard identifier == voiceSession.activeDeviceIdentifier else { return }
        if rc003VoiceExtension.isEnabled,
           rc003VoiceExtension.isActive,
           rc003VoiceExtension.bridge === bridge {
            if stop.reason == .audioStallTimeout {
                finishRC003VoiceExtensionTest(reason: "audio_stall_timeout")
            } else {
                voiceSession.isActive = false
                voiceSession.loggedBluetoothVoiceAudioDeviceIdentifier = nil
                rc003VoiceExtension.isAwaitingReopen = true
                rc003VoiceExtension.didReceiveAudio = false
                rc003VoiceExtension.extensionTimer?.cancel()
                rc003VoiceExtension.extensionTimer = nil
                rc003VoiceExtension.generation &+= 1
                let opened = bridge.requestMicrophoneOpen()
                if opened {
                    scheduleRC003VoiceExtensionOpenTimeout(
                        generation: rc003VoiceExtension.generation
                    )
                } else {
                    finishRC003VoiceExtensionTest(reason: "reopen_rejected")
                }
                AppLogger.shared.write(
                    "RC003 EXTENSION physical_stop reopen_requested=\(opened) " +
                        "generation=\(rc003VoiceExtension.generation)"
                )
                return
            }
        }
        if smartToggle.state.shouldReopenOnPhysicalStop(
            bridgeID: identifier,
            stopReason: stop.reason,
            localCloseRequested: stop.localCloseRequested,
            hasReceivedAudio: hasReceivedAudioInCurrentBluetoothPress,
            allowsDelayedZeroAudioShortTap: supportsDelayedZeroAudioShortTap(for: bridge),
            at: stop.at
        ) {
            enterG9N9NSmartToggleAwaitingReopen(bridge: bridge, identifier: identifier)
            return
        }
        let stoppedByAudioStallTimeout = stop.reason == .audioStallTimeout
        let stallTimeoutSeconds = max(
            1,
            Int((bridge.audioStallTimeout ?? BluetoothRemoteBridge.defaultAudioStallTimeout).rounded())
        )
        let suppressStopTap = smartToggle.ownerBridgeID == identifier && smartToggle.suppressNextTapStopOnClose
        if smartToggle.ownerBridgeID == identifier {
            clearG9N9NSmartToggleState(reason: "session_stopped")
        }
        let currentSessionUsesTapMode = voiceSession.activeVoiceTarget?.usesTapMode
            ?? settings.effectiveVoiceTapModeEnabled
        voiceSession.end()
        voiceSession.commandAudio.cancel()
        if longRecordingBridge === bridge {
            if longRecordingRequested {
                finishLongRecording(reason: "remote_stop")
            } else if longRecordingCloseTimer != nil {
                finishLongRecording(reason: "close_confirmed")
            }
        }
        let handledByTapMode: Bool
        if currentSessionUsesTapMode {
            handledByTapMode = suppressStopTap
                ? voiceTapSession.cancelVoiceWithoutStopTap()
                : voiceTapSession.stopVoice()
        } else {
            handledByTapMode = false
        }
        let traceID = voiceSession.activeBluetoothVoiceTraceID ?? 0
        let durationMilliseconds = voiceSession.bluetoothVoiceTraceStartedAt.map {
            max(0, Int(Date().timeIntervalSince($0) * 1_000))
        } ?? 0
        let shouldFlushAudio = BluetoothVoiceStopPolicy.shouldFlushAudio(
            handledByTapMode: handledByTapMode
        )
        let pendingBuffers = audio.output.pendingVoiceBufferCountForDiagnostics
        let tailSnapshot = voiceSession.bluetoothVoiceTailDiagnostics.snapshot(
            at: ProcessInfo.processInfo.systemUptime
        )
        AppLogger.shared.write(
            "ATVV STREAM summary trace=\(traceID) model=\(voiceSession.bluetoothVoiceTraceModel.rawValue) " +
                "session=\(stop.sessionID) stop_reason=\(stop.reason?.rawValue ?? "unknown") " +
                "duration_ms=\(durationMilliseconds) batches=\(voiceSession.bluetoothVoiceDecodedBatchCount) " +
                "samples=\(voiceSession.bluetoothVoiceDecodedSampleCount) " +
                "enqueue_failures=\(voiceSession.bluetoothVoiceEnqueueFailureCount) " +
                "route=\(voiceSession.bluetoothVoiceTraceRoute) pending_buffers=\(pendingBuffers) " +
                "flush=\(shouldFlushAudio) audio_ready=\(audio.output.isReadyForVoicePlayback) " +
                "audio_state={\(audio.output.diagnosticState())}"
        )
        AppLogger.shared.write(
            "ATVV STREAM tail trace=\(traceID) model=\(voiceSession.bluetoothVoiceTraceModel.rawValue) " +
                "route=\(voiceSession.bluetoothVoiceTraceRoute) " +
                "fn_pressed_at_stop=\(preferredInputSourceMonitor.functionKeyIsPressedForDiagnostics) " +
                "last_audio_age_ms=\(tailSnapshot.lastAudioAgeMilliseconds.map(String.init) ?? "none") " +
                "tail_ms=\(tailSnapshot.durationMilliseconds) " +
                "tail_samples=\(tailSnapshot.sampleCount) " +
                "tail_nonzero=\(tailSnapshot.nonZeroSampleCount) " +
                "tail_peak=\(tailSnapshot.peak) tail_rms=\(tailSnapshot.rms) " +
                "final_window_ms=\(tailSnapshot.finalWindowDurationMilliseconds) " +
                "final_window_samples=\(tailSnapshot.finalWindowSampleCount) " +
                "final_window_nonzero=\(tailSnapshot.finalWindowNonZeroSampleCount) " +
                "final_window_peak=\(tailSnapshot.finalWindowPeak) " +
                "final_window_rms=\(tailSnapshot.finalWindowRMS)"
        )
        audio.output.logWhenPendingVoiceAudioDrains(
            context: "trace=\(traceID) model=\(voiceSession.bluetoothVoiceTraceModel.rawValue)"
        )
        voiceSession.activeBluetoothVoiceTraceID = nil
        voiceSession.bluetoothVoiceTraceStartedAt = nil
        voiceSession.bluetoothVoiceTailDiagnostics.reset()
        finishBluetoothVoicePlayback(deviceIdentifier: identifier, handledByTapMode: handledByTapMode)
        if stoppedByAudioStallTimeout {
            presentVoiceAudioStallStopNotice(timeoutSeconds: stallTimeoutSeconds)
        }
    }

    /// Capture has ended, but a held dictation key must outlive all queued PCM.
    /// Fn-tap mode already owns its own drain and stop pulse.
    func finishBluetoothVoicePlayback(
        deviceIdentifier: UUID,
        handledByTapMode: Bool,
        drainAudio: ((TimeInterval, @escaping (VirtualAudioDrainOutcome) -> Void) -> Void)? = nil,
        releaseKey: (() -> Void)? = nil
    ) {
        let release = releaseKey ?? { [weak self] in
            self?.releaseVoiceKeyIfNeeded(forceSoftware: true)
        }
        guard !handledByTapMode, voiceKeyLatch.isHeld, heldVoiceKeyMode != nil else {
            release()
            endVoiceSessionIfNeeded(flushAudio: false)
            if !voiceSession.isActive && !voiceTapSession.hasPendingAudioSession {
                voiceSession.clearActiveVoiceTarget()
            }
            releaseVirtualAudioOutputIfUnused(reason: "bluetooth_voice_finished")
            return
        }
        let id = UUID()
        voiceSession.pendingKeyRelease = (id, deviceIdentifier)
        let maximumDelay = max(0.75, audio.output.pendingPlaybackDuration + 0.75)
        AppLogger.shared.write("VOICE HOLD playback_stop id=\(id) phase=requested timeout_ms=\(Int(maximumDelay * 1_000))")
        let drain = drainAudio ?? { [weak self] delay, completion in
            self?.audio.output.endSessionAfterDraining(
                source: "voice_hold", maximumDelay: delay, completion: completion
            )
        }
        drain(maximumDelay) { [weak self] outcome in
            guard let self, self.voiceSession.pendingKeyRelease?.id == id else { return }
            self.voiceSession.pendingKeyRelease = nil
            AppLogger.shared.write("VOICE HOLD playback_stop id=\(id) phase=completed result=\(outcome.rawValue)")
            release()
            self.endVoiceSessionIfNeeded(flushAudio: false)
            if !self.voiceSession.isActive && !self.voiceTapSession.hasPendingAudioSession {
                self.voiceSession.clearActiveVoiceTarget()
            }
            self.releaseVirtualAudioOutputIfUnused(reason: "bluetooth_voice_finished")
        }
    }

    func bluetoothBridge(_ bridge: BluetoothRemoteBridge, didDecode samples: [Int16]) {
        guard let identifier = bridge.deviceIdentifier else { return }
        if identifier == voiceSession.pendingStart.identifier {
            let appendResult = voiceSession.pendingStart.appendPreservingOrder(samples)
            if appendResult.accepted {
                if appendResult.overflowSamples > 0 {
                    failBluetoothVoiceConfiguration(
                        bridge,
                        identifier: identifier,
                        reason: "configuration_buffer_overflow",
                        overflowSamples: appendResult.overflowSamples
                    )
                } else {
                    AppLogger.shared.write(
                        "ATVV AUDIO buffered_during_configuration samples=\(samples.count) " +
                            "total=\(voiceSession.pendingStart.audio.bufferedSampleCount)"
                    )
                }
                return
            }
        }
        guard identifier == voiceSession.activeDeviceIdentifier else { return }
        if voiceSession.commandAudio.appendIfWaiting(samples) {
            AppLogger.shared.write(
                "ATVV AUDIO buffered_before_command samples=\(samples.count) " +
                    "total=\(voiceSession.commandAudio.bufferedSampleCount)"
            )
            return
        }
        routeBluetoothVoiceSamples(samples, from: bridge, identifier: identifier)
    }

    private func failBluetoothVoiceConfiguration(
        _ bridge: BluetoothRemoteBridge,
        identifier: UUID,
        reason: String,
        overflowSamples: Int = 0
    ) {
        let operationID = voiceSession.pendingStart.operationID?.uuidString ?? "none"
        let interruptedSamples = voiceSession.pendingStart.audio.bufferedSampleCount + overflowSamples
        voiceSession.pendingStart.cancel(ifOwnedBy: identifier)
        voiceSession.stopRequested = false
        if smartToggle.ownerBridgeID == identifier {
            clearG9N9NSmartToggleState(reason: reason)
        }
        // While warm, the warm mic alone decides what happens to the stream.
        if let warmMic = bridge.warmMic { warmMic.inputFailed() }
        else { _ = bridge.requestMicrophoneClose() }
        AppLogger.shared.write(
            "ATVV STREAM phase=failed result=failed reason=\(reason) completion=forced " +
                "operation_id=\(operationID) interrupted_samples=\(interruptedSamples)"
        )
        bluetoothBridgeDidStopVoice(bridge)
    }

    private func flushPendingCommandVoiceAudio(for bridge: BluetoothRemoteBridge) {
        let samples = voiceSession.commandAudio.drain()
        guard !samples.isEmpty, let identifier = bridge.deviceIdentifier else { return }
        AppLogger.shared.write("ATVV AUDIO flush_before_command samples=\(samples.count)")
        routeBluetoothVoiceSamples(samples, from: bridge, identifier: identifier, isPreRoll: true)
    }

    private func routeBluetoothVoiceSamples(
        _ samples: [Int16],
        from bridge: BluetoothRemoteBridge,
        identifier: UUID,
        isPreRoll: Bool = false
    ) {
        guard identifier == voiceSession.activeDeviceIdentifier else { return }
        let deliveryGeneration = voiceSession.voiceAudioDeliveryDiagnostic.generation
        let currentSessionUsesTapMode = voiceSession.activeVoiceTarget?.usesTapMode
            ?? settings.effectiveVoiceTapModeEnabled
        let handledByTapMode = currentSessionUsesTapMode
            && voiceTapSession.receive(samples, isPreRoll: isPreRoll)
        let enqueued: Bool
        if handledByTapMode {
            enqueued = true
        } else {
            enqueued = audio.output.enqueue(
                samples: samples,
                deliveryGeneration: deliveryGeneration,
                isPreRoll: isPreRoll
            )
            recordVoiceAudioEnqueueOutcome(
                accepted: enqueued,
                deliveryGeneration: deliveryGeneration
            )
        }
        recordVoiceAudioReceipt(
            samples: samples,
            route: handledByTapMode ? .virtualAudioViaTap : .virtualAudioDirect
        )
        if enqueued { bridge.warmMic?.noteRoutedAudio(viaTap: handledByTapMode) }
        voiceSession.bluetoothVoiceDecodedBatchCount += 1
        voiceSession.bluetoothVoiceDecodedSampleCount += samples.count
        voiceSession.bluetoothVoiceTailDiagnostics.append(samples, at: ProcessInfo.processInfo.systemUptime)
        if case let .handsFreeActive(ownerID) = smartToggle.phase,
           ownerID == identifier {
            voiceSilenceNoticeTracker.audioReceived(at: bridge.nowUptime())
        }
        publishCurrentVoiceSampleReceiptIfNeeded(sampleCount: samples.count)
        if !enqueued {
            voiceSession.bluetoothVoiceEnqueueFailureCount += 1
        }
        voiceSession.bluetoothVoiceTraceRoute = handledByTapMode ? "tap" : "virtual_audio"
        if voiceSession.loggedBluetoothVoiceAudioDeviceIdentifier != identifier {
            voiceSession.loggedBluetoothVoiceAudioDeviceIdentifier = identifier
            let model = settings.profileID(forBluetoothIdentifier: identifier)
                .flatMap { id in settings.remoteDeviceProfiles.first(where: { $0.id == id })?.model }
                ?? .unknown
            AppLogger.shared.write(
                "ATVV AUDIO routed trace=\(voiceSession.activeBluetoothVoiceTraceID ?? 0) " +
                    "model=\(model.rawValue) route=\(voiceSession.bluetoothVoiceTraceRoute) " +
                    "accepted=\(enqueued) first_batch_samples=\(samples.count) " +
                    "pending_buffers=\(audio.output.pendingVoiceBufferCountForDiagnostics)"
            )
        }
        if rc003VoiceExtension.isEnabled,
           rc003VoiceExtension.isActive,
           rc003VoiceExtension.bridge === bridge,
           !rc003VoiceExtension.isAwaitingReopen,
           !rc003VoiceExtension.didReceiveAudio {
            rc003VoiceExtension.didReceiveAudio = true
            startRC003VoiceExtensionTimer()
            AppLogger.shared.write(
                "RC003 EXTENSION AUDIO_READY session_segment=\(voiceSession.activeBluetoothVoiceTraceID ?? 0) " +
                    "samples=\(samples.count)"
            )
        }
    }

    func bluetoothBridge(_ bridge: BluetoothRemoteBridge, didUpdateBatteryLevel level: Int?) {
        guard let profileID = remoteProfileID(for: bridge) else {
            if let identifier = bluetoothIdentifier(for: bridge) {
                pendingRemoteBatteryLevels[identifier] = level
                AppLogger.shared.write(
                    "REMOTE PROFILE_DIAGNOSTIC phase=buffered " +
                        "result=\(level == nil ? "invalidated" : "deferred") " +
                        "reason=handshake_pending kind=battery"
                )
            }
            return
        }
        if let level {
            remoteBatteryLevels[profileID] = min(100, max(0, level))
        } else {
            remoteBatteryLevels.removeValue(forKey: profileID)
        }
    }

    func bluetoothBridge(
        _ bridge: BluetoothRemoteBridge,
        didIdentifyRemoteModel model: RemoteModel
    ) {
        guard let profileID = remoteProfileID(for: bridge) else {
            if let identifier = bluetoothIdentifier(for: bridge) {
                pendingRemoteModels[identifier] = model
                AppLogger.shared.write(
                    "REMOTE PROFILE_DIAGNOSTIC phase=buffered result=deferred " +
                        "reason=handshake_pending kind=model"
                )
            }
            return
        }
        settings.updateRemoteProfileModel(profileID, model: model)
        learnSelectedRemoteHIDIdentity(bridge)
        refreshRemoteDeviceNames(reason: .connection)
    }

    func bluetoothBridge(
        _ bridge: BluetoothRemoteBridge,
        didUpdatePowerState state: RemotePowerState?
    ) {
        guard let profileID = remoteProfileID(for: bridge) else {
            if let identifier = bluetoothIdentifier(for: bridge) {
                pendingRemotePowerStates[identifier] = state
                AppLogger.shared.write(
                    "REMOTE PROFILE_DIAGNOSTIC phase=buffered " +
                        "result=\(state == nil ? "invalidated" : "deferred") " +
                        "reason=handshake_pending kind=power"
                )
            }
            return
        }
        if let state {
            remotePowerStates[profileID] = state
        } else {
            remotePowerStates.removeValue(forKey: profileID)
        }
    }

    func bluetoothBridge(
        _ bridge: BluetoothRemoteBridge,
        didReceiveVendorButtonEvent button: RemoteButton,
        isDown: Bool
    ) {
        guard !audio.suspensionState.suspendsHIDMonitoring else { return }
        guard let profileID = remoteProfileID(for: bridge),
              let profile = settings.remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return }
        vendorGATTButtonObservedProfileIDs.insert(profileID)
        let targetMonitor: HIDRemoteMonitor
        if let fingerprint = profile.hidFingerprint, let bound = hidMonitors[fingerprint] {
            targetMonitor = bound
        } else if let btleMonitor = btleLogMonitors[profileID] {
            targetMonitor = btleMonitor
        } else if let existing = vendorGATTMonitors[profileID] {
            targetMonitor = existing
        } else {
            let monitor = makeHIDMonitor(profileID: profileID, targetFingerprint: nil)
            vendorGATTMonitors[profileID] = monitor
            targetMonitor = monitor
        }
        targetMonitor.handleVendorGATTButtonEvent(button, isDown: isDown, model: profile.model)
    }

    func batteryLevel(for profileID: UUID) -> Int? {
        remoteBatteryLevels[profileID]
    }

    func powerState(for profileID: UUID) -> RemotePowerState? {
        remotePowerStates[profileID]
    }

    func systemDeviceName(for profile: RemoteDeviceProfile) -> String? {
        remoteSystemDeviceNames[profile.id]
            ?? RemoteDeviceNamePolicy.observedSystemName(from: profile.lastObservedSystemName)
    }

#if DEBUG
    func configureRemoteCardsForSettingsScreenshot(
        profileIDs: Set<UUID>,
        systemNames: [UUID: String],
        batteryLevels: [UUID: Int],
        powerStates: [UUID: RemotePowerState]
    ) {
        guard ProcessInfo.processInfo.environment["REMOTE_BUDDY_SETTINGS_SCREENSHOT_DIR"] != nil ||
                ProcessInfo.processInfo.environment["REMOTE_BUDDY_ONBOARDING_SCREENSHOT_DIR"] != nil else {
            return
        }
        connectedRemoteProfileIDs = profileIDs
        remoteSystemDeviceNames = systemNames
        remoteBatteryLevels = batteryLevels
        remotePowerStates = powerStates
    }

#endif

    func isRemoteConnected(_ profileID: UUID) -> Bool {
        connectedRemoteProfileIDs.contains(profileID)
    }

    func remoteConnectionDisplayState(for profileID: UUID) -> RemoteConnectionDisplayState {
        if connectedRemoteProfileIDs.contains(profileID) {
            return .connected
        }
        return remoteConnectionStates[profileID] ?? .disconnected
    }

    func bluetoothBridgeDidChangeConnectionPresentation(_ bridge: BluetoothRemoteBridge) {
        refreshBluetoothPresentation()
    }

    func bluetoothBridge(
        _ bridge: BluetoothRemoteBridge,
        didChange state: BluetoothBridgeState
    ) {
        let bridgeObjectID = ObjectIdentifier(bridge)
        let previousState = connections.states[bridgeObjectID]
        let shouldReapplyHIDSettings = Self.shouldReapplyHIDSettings(
            previousState: previousState,
            currentState: state
        )
        connections.states[bridgeObjectID] = state
        if case .ready = state {
            _ = registerBluetoothBridgeIfNeeded(bridge)
            learnSelectedRemoteHIDIdentity(bridge)
            if !audio.suspensionState.isSuspended { voiceTapSession.resume() }
            if shouldReapplyHIDSettings {
                applyHIDSettings()
                if let identifier = bluetoothIdentifier(for: bridge) {
                    btleServerReportLogSource?.notifyPeripheralReconnected(identifier)
                }
                scheduleHIDMappingRecoveryIfNeeded()
            }
        } else {
            bridge.warmMic?.stop(reason: "not_ready")
            voiceFunctionMapper.pruneAppliedServices()
            if readyBluetoothBridgeCount == 0 {
                cancelHIDMappingRecovery(reason: "bluetooth_not_ready")
            }
            let identifier = bluetoothIdentifier(for: bridge)
            if let identifier {
                cancelPendingBluetoothVoiceStart(for: identifier)
                let hadBattery = pendingRemoteBatteryLevels.removeValue(forKey: identifier) != nil
                let hadPower = pendingRemotePowerStates.removeValue(forKey: identifier) != nil
                let hadModel = pendingRemoteModels.removeValue(forKey: identifier) != nil
                if hadBattery || hadPower || hadModel {
                    AppLogger.shared.write(
                        "REMOTE PROFILE_DIAGNOSTIC phase=cancelled result=discarded " +
                            "reason=bridge_not_ready battery=\(hadBattery) " +
                            "power=\(hadPower) model=\(hadModel)"
                    )
                }
                if let profileID = settings.profileID(forBluetoothIdentifier: identifier) {
                    remoteBatteryLevels.removeValue(forKey: profileID)
                    remotePowerStates.removeValue(forKey: profileID)
                    if let profile = settings.remoteDeviceProfiles.first(where: { $0.id == profileID }),
                       let fingerprint = profile.hidFingerprint {
                        hidMonitors[fingerprint]?.releaseVendorGATTInteractions()
                    }
                    btleLogMonitors[profileID]?.releaseVendorGATTInteractions()
                    vendorGATTMonitors.removeValue(forKey: profileID)?.stop()
                }
            }
            let smartToggleOwnedByBridge = smartToggle.ownerBridgeID == identifier ||
                smartToggle.bridge === bridge
            let voiceWasActive = smartToggleOwnedByBridge ||
                BluetoothVoiceDeviceOwnershipPolicy.matches(identifier, active: voiceSession.activeDeviceIdentifier) ||
                BluetoothVoiceDeviceOwnershipPolicy.matches(identifier, active: voiceSession.pendingKeyRelease?.deviceIdentifier)
            if voiceWasActive {
                if rc003VoiceExtension.isEnabled,
                   rc003VoiceExtension.isActive,
                   rc003VoiceExtension.bridge === bridge {
                    finishRC003VoiceExtensionTest(reason: "bluetooth_not_ready")
                }
                if smartToggleOwnedByBridge {
                    clearG9N9NSmartToggleState(reason: "bluetooth_not_ready")
                }
                voiceSession.end()
                voiceSession.pendingKeyRelease = nil
                voiceSession.commandAudio.cancel()
                _ = voiceTapSession.stopVoice()
                releaseVoiceKeyIfNeeded(forceSoftware: true)
                endVoiceSessionIfNeeded(flushAudio: false)
            }
            if longRecordingBridge === bridge {
                finishLongRecording(reason: "bluetooth_not_ready")
            }
        }
        refreshBluetoothPresentation()
        if case .ready = state { refreshRemoteDeviceNames(reason: .connection) }
        if isConnected {
            if !audio.suspensionState.isSuspended { voiceTapSession.resume() }
            if shouldKeepVirtualAudioActive {
                cancelVirtualAudioReleaseIfPending(trigger: "bluetooth_ready")
                _ = ensureVirtualAudioOutputReady(reason: "bluetooth_ready")
            } else if !isAudioOutputReady {
                AppLogger.shared.write(
                    "AUDIO REBIND deferred reason=bluetooth_ready " +
                        "system_suspended=\(audio.suspensionState.isSuspended) " +
                        "reasons=\(audio.suspensionState.diagnostic)"
                )
            }
        } else {
            voiceTapSession.suspend { [weak self] _ in
                self?.releaseVirtualAudioOutputIfUnused(reason: "bluetooth_not_ready")
            }
        }
    }

    func bluetoothBridgeShouldCloseStreamingOnRemoteOpenRequest(_ bridge: BluetoothRemoteBridge) -> Bool {
        guard let identifier = bridge.deviceIdentifier else { return false }
        return smartToggle.state.shouldStopOnRemoteOpenRequest(bridgeID: identifier)
    }

    func bluetoothBridgeShouldStopToggleVoiceOnRemoteAudioStart(
        _ bridge: BluetoothRemoteBridge,
        interaction: UInt8?,
        incomingSessionID: UInt8?
    ) -> Bool {
        guard let identifier = bridge.deviceIdentifier else { return false }
        return smartToggle.state.shouldStopOnRemoteAudioStart(
            bridgeID: identifier,
            interaction: interaction,
            activeSessionID: bridge.activeStreamSessionID,
            incomingSessionID: incomingSessionID
        )
    }

    func bluetoothBridgeIsClosingToggleVoice(_ bridge: BluetoothRemoteBridge) -> Bool {
        guard let identifier = bridge.deviceIdentifier,
              case .closing(identifier) = smartToggle.phase
        else { return false }
        return true
    }

    func bluetoothBridgeDidRequestStopToggleVoice(_ bridge: BluetoothRemoteBridge) {
        guard let identifier = bridge.deviceIdentifier,
              smartToggle.ownerBridgeID == identifier
        else { return }
        if !bridge.streaming {
            abortG9N9NSmartToggleSession(reason: "second_press_before_stream", requestClose: false)
            return
        }
        _ = smartToggle.state.enterClosing(bridgeID: identifier)
        cancelG9N9NSmartToggleTimers()
    }
}
