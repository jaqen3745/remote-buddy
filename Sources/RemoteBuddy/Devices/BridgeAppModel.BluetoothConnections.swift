import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

extension BridgeAppModel {
    var selectedBluetoothBridge: BluetoothRemoteBridge? {
        guard let identifier = settings.selectedRemoteProfile?.bluetoothIdentifier else { return nil }
        return connections.bridges[identifier]
    }

    func startBluetoothConnections(userInitiated: Bool = false) {
        let identifiers = Set(settings.remoteDeviceProfiles.compactMap(\.bluetoothIdentifier))
        for identifier in identifiers where connections.bridges[identifier] == nil {
            let bridge = BluetoothRemoteBridge(
                settings: settings,
                delegate: self,
                targetIdentifier: identifier,
                enabledFamilies: .allSupported
            )
            observeRemoteHIDIdentity(bridge)
            connections.bridges[identifier] = bridge
            bridge.setSystemSuspended(
                audio.suspensionState.isSuspended,
                reason: "bridge_start"
            )
            bridge.start(userInitiated: userInitiated)
        }
        synchronizeBluetoothDiscovery()
    }

    var shouldDiscoverNewBluetoothRemotes: Bool {
        // A remote may only enter the list through an explicit user action:
        // the device step of the wizard, or the Add Device page (both put the
        // wizard on a device step). An empty profile list is not itself a
        // request — on a fresh install the wizard starts on permissions, where
        // adopting a system-paired remote would silently register it before
        // the user ever chose to add a device. Removing the last remote also
        // must not re-enroll system-paired hardware on its own.
        guard !settings.isOnboardingComplete else { return false }
        return [.remoteAvailability, .remote, .controls].contains(settings.onboardingStep)
    }

    func synchronizeBluetoothDiscovery() {
        guard started else { return }
        if shouldDiscoverNewBluetoothRemotes {
            startBluetoothDiscoveryIfNeeded()
        } else if let bridge = connections.discoveryBridge {
            connections.discoveryBridge = nil
            bridge.stop()
            connections.states.removeValue(forKey: ObjectIdentifier(bridge))
            refreshBluetoothPresentation()
            AppLogger.shared.write("BLE DISCOVERY phase=completed result=stopped reason=no_discovery_demand")
        }
    }

    func startBluetoothDiscoveryIfNeeded() {
        guard started, shouldDiscoverNewBluetoothRemotes, connections.discoveryBridge == nil else { return }
        let bridge = BluetoothRemoteBridge(
            settings: settings,
            delegate: self,
            enabledFamilies: .allSupported,
            adoptUnidentifiedATVVAsT1: { [weak self] in
                guard let self else { return false }
                return self.settings.onboardingStep == .remote &&
                    self.settings.onboardingControlSource == .t1Remote
            },
            excludedIdentifiers: { [weak self] in
                guard let self else { return [] }
                return Set(self.connections.bridges.keys).union(self.settings.excludedForgottenBluetoothIdentifiers())
            }
        )
        observeRemoteHIDIdentity(bridge)
        connections.discoveryBridge = bridge
        bridge.setSystemSuspended(
            audio.suspensionState.isSuspended,
            reason: "bridge_start"
        )
        bridge.start()
    }

    func registerBluetoothBridgeIfNeeded(
        _ bridge: BluetoothRemoteBridge,
        diagnosticLog: (String) -> Void = { AppLogger.shared.write($0) }
    ) -> UUID? {
        guard let identifier = bluetoothIdentifier(for: bridge) else {
            diagnosticLog(
                "REMOTE PROFILE phase=completed result=rejected reason=missing_identifier"
            )
            return nil
        }
        guard settings.allowsSetupCandidate(
            bluetoothIdentifier: identifier,
            model: bridge.identifiedModel
        ) else { return nil }
        guard bridge.bindVerifiedIdentity(identifier) else {
            diagnosticLog(
                "REMOTE PROFILE phase=completed result=rejected reason=identity_mismatch"
            )
            return nil
        }
        let existingProfileID = settings.profileID(forBluetoothIdentifier: identifier)
        let profileID = existingProfileID ?? settings.registerBluetoothRemote(identifier: identifier, model: bridge.identifiedModel ?? .unknown)
        var attachedBridge = false
        if connections.discoveryBridge === bridge {
            connections.discoveryBridge = nil
            connections.bridges[identifier] = bridge
            startBluetoothDiscoveryIfNeeded()
            attachedBridge = true
        } else if connections.bridges[identifier] == nil {
            connections.bridges[identifier] = bridge
            attachedBridge = true
        }
        let appliedStatus = applyPendingRemoteStatus(identifier: identifier, profileID: profileID)
        if existingProfileID == nil || attachedBridge || appliedStatus {
            diagnosticLog(
                "REMOTE PROFILE phase=completed result=persisted reason=verified_remote_path " +
                    "created=\(existingProfileID == nil)"
            )
        }
        synchronizeBTLEServerLogSource()
        return profileID
    }

    @discardableResult
    private func applyPendingRemoteStatus(identifier: UUID, profileID: UUID) -> Bool {
        let hadBattery = pendingRemoteBatteryLevels[identifier] != nil
        let hadPower = pendingRemotePowerStates[identifier] != nil
        let hadModel = pendingRemoteModels[identifier] != nil
        if let level = pendingRemoteBatteryLevels.removeValue(forKey: identifier) {
            remoteBatteryLevels[profileID] = min(100, max(0, level))
        }
        if let powerState = pendingRemotePowerStates.removeValue(forKey: identifier) {
            remotePowerStates[profileID] = powerState
        }
        if let model = pendingRemoteModels.removeValue(forKey: identifier) {
            settings.updateRemoteProfileModel(profileID, model: model)
            refreshRemoteDeviceNames(reason: .connection)
        }
        if hadBattery || hadPower || hadModel {
            AppLogger.shared.write(
                "REMOTE PROFILE_DIAGNOSTIC phase=completed result=applied reason=profile_ready " +
                    "battery=\(hadBattery) power=\(hadPower) model=\(hadModel)"
            )
            return true
        }
        return false
    }

    func bluetoothIdentifier(for bridge: BluetoothRemoteBridge) -> UUID? {
        bridge.deviceIdentifier ?? connections.bridges.first(where: { $0.value === bridge })?.key
    }

    func remoteProfileID(for bridge: BluetoothRemoteBridge) -> UUID? {
        guard let identifier = bluetoothIdentifier(for: bridge) else { return nil }
        return settings.profileID(forBluetoothIdentifier: identifier)
    }

    func selectRemoteProfile(_ profileID: UUID) {
        guard profileID != settings.selectedRemoteProfileID else { return }
        if warmMic?.profileID != profileID { warmMic?.stop(reason: "profile_changed") }
        settings.selectRemoteProfile(profileID)
        refreshBluetoothPresentation()
        if !settings.isOnboardingComplete {
            synchronizeBTLEServerLogSource()
        }
    }

    @discardableResult
    func removeRemoteDevice(_ profileID: UUID) -> Bool {
        performRemoveRemoteDevice(profileID, discardingSetupCandidate: false)
    }

    @discardableResult
    private func performRemoveRemoteDevice(_ profileID: UUID, discardingSetupCandidate: Bool) -> Bool {
        if !discardingSetupCandidate {
            guard !isVoiceConfigurationBusy else { return false }
        }
        guard let profile = settings.remoteDeviceProfiles.first(where: { $0.id == profileID }) else {
            return false
        }
        if discardingSetupCandidate {
            cancelVoiceActivityForRemoval(of: profile)
        }
        guard settings.removeRemoteProfile(profileID, rememberAsForgotten: !discardingSetupCandidate) else { return false }
        if let identifier = profile.bluetoothIdentifier {
            if let bridge = connections.bridges.removeValue(forKey: identifier) {
                bridge.stop()
                connections.states.removeValue(forKey: ObjectIdentifier(bridge))
            }
            if let discovery = connections.discoveryBridge, discovery.deviceIdentifier == identifier {
                connections.discoveryBridge = nil
                discovery.stop()
                connections.states.removeValue(forKey: ObjectIdentifier(discovery))
                startBluetoothDiscoveryIfNeeded()
            }
            remoteDeviceInformation.removeValue(forKey: identifier)
            pendingRemoteBatteryLevels.removeValue(forKey: identifier)
            pendingRemotePowerStates.removeValue(forKey: identifier)
            pendingRemoteModels.removeValue(forKey: identifier)
        }
        if let removedMonitor = btleLogMonitors.removeValue(forKey: profileID) {
            appliedHIDMonitoringConfiguration = nil
            removedMonitor.stop()
        }
        if let removedVendorMonitor = vendorGATTMonitors.removeValue(forKey: profileID) {
            removedVendorMonitor.stop()
        }
        if let fingerprint = profile.hidFingerprint {
            appliedHIDMonitoringConfiguration = nil
            hidMonitors.removeValue(forKey: fingerprint)?.stop()
            if discoveryHIDMonitor?.deviceFingerprint == fingerprint {
                discoveryHIDMonitor?.stop()
                discoveryHIDMonitor = nil
                startHIDDiscoveryIfNeeded()
            }
        }
        remoteConnectionStates.removeValue(forKey: profileID)
        remoteBatteryLevels.removeValue(forKey: profileID)
        remotePowerStates.removeValue(forKey: profileID)
        remoteSystemDeviceNames.removeValue(forKey: profileID)
        vendorGATTButtonObservedProfileIDs.remove(profileID)
        refreshBluetoothPresentation()
        synchronizeBTLEServerLogSource()
        AppLogger.shared.write("REMOTE PROFILE phase=completed result=removed")
        return true
    }

    private func cancelVoiceActivityForRemoval(of profile: RemoteDeviceProfile) {
        if let identifier = profile.bluetoothIdentifier {
            if voiceSession.pendingStart.cancel(ifOwnedBy: identifier) {
                voiceSession.stopRequested = false
            }
            if let bridge = connections.bridges[identifier] {
                if rc003VoiceExtension.isEnabled,
                   rc003VoiceExtension.isActive,
                   rc003VoiceExtension.bridge === bridge {
                    finishRC003VoiceExtensionTest(reason: "onboarding_remote_removed")
                }
                if longRecordingBridge === bridge {
                    finishLongRecording(reason: "onboarding_remote_removed")
                }
                if smartToggle.ownerBridgeID == identifier || smartToggle.bridge === bridge {
                    clearG9N9NSmartToggleState(reason: "onboarding_remote_removed")
                }
            }
            let ownsActiveVoice = BluetoothVoiceDeviceOwnershipPolicy.matches(
                identifier,
                active: voiceSession.activeDeviceIdentifier
            ) || BluetoothVoiceDeviceOwnershipPolicy.matches(
                identifier, active: voiceSession.pendingKeyRelease?.deviceIdentifier
            ) || (voiceSession.activeDeviceIdentifier == nil && voiceSession.pendingKeyRelease == nil)
            if ownsActiveVoice && (voiceSession.isActive || isVoiceConfigurationBusy) {
                voiceSession.isActive = false
                voiceSession.activeDeviceIdentifier = nil
                voiceSession.commandAudio.cancel()
                _ = voiceTapSession.stopVoice()
                releaseVoiceKeyIfNeeded(forceSoftware: true)
                endVoiceSessionIfNeeded(flushAudio: false)
            }
        }
        if profile.hidFingerprint != nil, isVoiceConfigurationBusy {
            if longRecordingRequested {
                finishLongRecording(reason: "onboarding_remote_removed")
            }
            _ = voiceTapSession.stopVoice()
            _ = releaseVoiceKeyIfNeeded()
            endVoiceSessionIfNeeded(flushAudio: false)
        }
    }

    func removeUncommittedOnboardingRemotes() {
        for profileID in settings.uncommittedOnboardingRemoteProfileIDs() {
            _ = performRemoveRemoteDevice(profileID, discardingSetupCandidate: true)
        }
    }

    func completeOnboardingSetup() {
        finalizeOnboardingSetup {
            settings.completeOnboarding()
        }
    }

    func skipOnboardingSetup() {
        guard !settings.isOnboardingComplete, !settings.canDismissOnboarding else { return }
        finalizeOnboardingSetup {
            settings.skipOnboarding()
        }
    }

    private func finalizeOnboardingSetup(_ updateSettings: () -> Void) {
        for profileID in settings.unconfirmedTransientRemoteProfileIDs() {
            _ = performRemoveRemoteDevice(profileID, discardingSetupCandidate: true)
        }
        updateSettings()
        applyHIDSettings()
        refreshRemoteDiscovery()
    }

    func dismissOnboardingSetup() {
        guard settings.canDismissOnboarding else { return }
        removeUncommittedOnboardingRemotes()
        settings.dismissOnboarding()
        if let profileID = settings.selectedRemoteProfileID {
            selectRemoteProfile(profileID)
        }
        applyHIDSettings()
        refreshRemoteDiscovery()
    }

    var onboardingRemoteProfiles: [RemoteDeviceProfile] {
        settings.remoteDeviceProfiles.filter {
            connectedRemoteProfileIDs.contains($0.id) &&
                Self.canLearnHIDIdentity(model: $0.model, source: settings.onboardingControlSource)
        }
    }

    func selectOnboardingRemoteIfNeeded() {
        guard settings.onboardingStep == .remote else { return }
        let profiles = onboardingRemoteProfiles
        guard !profiles.contains(where: { $0.id == settings.selectedRemoteProfileID }),
              profiles.count == 1, let profile = profiles.first else { return }
        selectRemoteProfile(profile.id)
    }

    func selectDefaultMappingRemoteIfAvailable() {
        let localization = LocalizationSnapshot(language: settings.applicationLanguage)
        let connectedProfiles = RemoteDeviceNamePolicy.sortedForCards(
            settings.remoteDeviceProfiles.filter { isRemoteConnected($0.id) },
            modelName: { localization.text($0.displayNameFallbackKey) },
            systemName: { self.systemDeviceName(for: $0) }
        )
        guard let profile = RemoteDeviceNamePolicy.defaultMappingProfile(
            from: connectedProfiles
        ) else {
            let reason = connectedProfiles.isEmpty ? "no_connected_remote" : "no_default_candidate"
            let selectedModel = settings.selectedRemoteProfile?.model.rawValue ?? "none"
            AppLogger.shared.write(
                "REMOTE MAPPING_DEFAULT phase=completed result=preserved " +
                    "reason=\(reason) selected_model=\(selectedModel)"
            )
            return
        }
        guard profile.id != settings.selectedRemoteProfileID else {
            AppLogger.shared.write(
                "REMOTE MAPPING_DEFAULT phase=completed result=preserved " +
                    "reason=default_already_selected model=\(profile.model.rawValue)"
            )
            return
        }
        let family = RemoteCatalog.descriptor(for: profile.model).protocolFamily?.rawValue ?? "unknown"
        AppLogger.shared.write(
            "REMOTE MAPPING_DEFAULT phase=completed result=selected " +
                "reason=default_candidate family=\(family) model=\(profile.model.rawValue)"
        )
#if DEBUG
        if ProcessInfo.processInfo.environment["REMOTE_BUDDY_SETTINGS_SCREENSHOT_DIR"] != nil {
            settings.selectRemoteProfile(profile.id)
            return
        }
#endif
        selectRemoteProfile(profile.id)
    }

    func activateRemoteProfile(for bridge: BluetoothRemoteBridge) -> UUID? {
        guard let profileID = registerBluetoothBridgeIfNeeded(bridge) else { return nil }
        selectRemoteProfile(profileID)
        return profileID
    }

    @discardableResult
    func applyObservedHardwareShortIDs(_ shortIDsByFingerprint: [String: String]) -> Int {
        var updated = 0
        for profile in settings.remoteDeviceProfiles {
            guard let fingerprint = profile.hidFingerprint,
                  let shortID = shortIDsByFingerprint[fingerprint]
            else { continue }
            if settings.updateRemoteProfileHardwareShortID(profile.id, shortID: shortID) {
                updated += 1
            }
        }
        return updated
    }

    /// Refresh display metadata without starting discovery, reconnecting, or changing device identity.
    func refreshRemoteDeviceNames(reason: RemoteDeviceNameRefreshReason) {
        guard started else { return }
        if settings.remoteDeviceProfiles.contains(where: { $0.hidFingerprint != nil }) {
            _ = applyObservedHardwareShortIDs(RemoteDeviceNameReader.readHIDShortIDs())
        }
        guard CBManager.authorization == .allowedAlways else { return }
        remoteDeviceNameRefreshOperation &+= 1
        var requested = 0
        var resolved = 0
        var changed = 0
        for (identifier, bridge) in connections.bridges {
            guard let profileID = settings.profileID(forBluetoothIdentifier: identifier),
                  connectedRemoteProfileIDs.contains(profileID)
            else { continue }
            requested += 1
            bridge.refreshBatteryState(reason: reason.rawValue)
            let name = bridge.currentSystemDeviceName()
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved += 1
            }
            if let name = RemoteDeviceNamePolicy.observedSystemName(from: name) {
                remoteSystemDeviceNames[profileID] = name
            }
            if settings.updateRemoteProfileSystemName(profileID, name: name) { changed += 1 }
        }
        AppLogger.shared.write(
            "REMOTE NAME REFRESH operation_id=\(remoteDeviceNameRefreshOperation) " +
                "phase=completed reason=\(reason.rawValue) requested=\(requested) " +
                "resolved=\(resolved) changed=\(changed) unavailable=\(requested - resolved)"
        )
    }

    func statusMessage(
        for bridge: BluetoothRemoteBridge,
        state: BluetoothBridgeState
    ) -> LocalizedMessage {
        Self.statusMessage(for: state, cachedTargetPauseReason: bridge.cachedTargetPauseReason)
    }

    static func statusMessage(
        for state: BluetoothBridgeState,
        cachedTargetPauseReason: BluetoothReconnectPolicy.CachedTargetPauseReason?
    ) -> LocalizedMessage {
        if state == .scanning || state == .reconnecting {
            switch RemoteConnectionDisplayState.resolve(
                bridgeState: state,
                cachedTargetPauseReason: cachedTargetPauseReason
            ) {
            case .sleeping:
                return LocalizedMessage("connection.status.sleeping")
            case .waitingForWake:
                return LocalizedMessage("connection.status.waiting_for_wake")
            case .connectionFailed:
                return LocalizedMessage("connection.status.connection_failed")
            case .connected, .connecting, .disconnected:
                break
            }
        }
        return state.message
    }

    private func fallbackBluetoothBridgeWithState() -> (BluetoothRemoteBridge, BluetoothBridgeState)? {
        for profile in settings.remoteDeviceProfiles {
            guard let identifier = profile.bluetoothIdentifier,
                  let bridge = connections.bridges[identifier],
                  let state = connections.states[ObjectIdentifier(bridge)]
            else { continue }
            return (bridge, state)
        }
        for identifier in connections.bridges.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let bridge = connections.bridges[identifier],
                  let state = connections.states[ObjectIdentifier(bridge)]
            else { continue }
            return (bridge, state)
        }
        if let discovery = connections.discoveryBridge,
           let state = connections.states[ObjectIdentifier(discovery)] {
            return (discovery, state)
        }
        return nil
    }

    func refreshBluetoothPresentation() {
        let allStates = connections.states.values
        let connectedBluetoothProfileIDs = Set<UUID>(connections.bridges.compactMap { identifier, bridge in
            guard let profileID = settings.profileID(forBluetoothIdentifier: identifier),
                  let state = connections.states[ObjectIdentifier(bridge)],
                  case .ready = state
            else { return nil }
            return profileID
        })
        connectedChromecastProfileIDs = Set(connectedBluetoothProfileIDs.filter { id in
            settings.remoteDeviceProfiles.first { $0.id == id }?.model.isGoogleRemote == true
        })
        connectedRemoteProfileIDs = connectedBluetoothProfileIDs
            .union(connectedChromecastProfileIDs)
        var resolvedStates: [UUID: RemoteConnectionDisplayState] = [:]
        for profile in settings.remoteDeviceProfiles {
            guard let identifier = profile.bluetoothIdentifier,
                  let bridge = connections.bridges[identifier]
            else { continue }
            resolvedStates[profile.id] = RemoteConnectionDisplayState.resolve(
                bridgeState: connections.states[ObjectIdentifier(bridge)],
                cachedTargetPauseReason: bridge.cachedTargetPauseReason
            )
        }
        if remoteConnectionStates != resolvedStates {
            remoteConnectionStates = resolvedStates
        }
        let bluetoothIsReady = allStates.contains { state in
            if case .ready = state { return true }
            return false
        }
        isConnected = bluetoothIsReady
            || !connectedChromecastProfileIDs.isEmpty
        if let selectedRemoteProfileID = settings.selectedRemoteProfileID,
                  connectedChromecastProfileIDs.contains(selectedRemoteProfileID) {
            let isGY3LE = settings.remoteDeviceProfiles.first { $0.id == selectedRemoteProfileID }?.model.isGoogleStreamerRemote == true
            connectionStatus = LocalizedMessage(
                isGY3LE ? "connection.status.google_streamer_connected" : "connection.status.chromecast_connected"
            )
        } else if let selectedBluetoothBridge,
           let state = connections.states[ObjectIdentifier(selectedBluetoothBridge)] {
            connectionStatus = statusMessage(for: selectedBluetoothBridge, state: state)
        } else if let ready = allStates.first(where: { state in
            if case .ready = state { return true }
            return false
        }) {
            connectionStatus = ready.message
        } else if !connectedChromecastProfileIDs.isEmpty {
            let isGY3LE = settings.remoteDeviceProfiles.first { connectedChromecastProfileIDs.contains($0.id) }?.model.isGoogleStreamerRemote == true
            connectionStatus = LocalizedMessage(
                isGY3LE ? "connection.status.google_streamer_connected" : "connection.status.chromecast_connected"
            )
        } else if let (fallbackBridge, state) = fallbackBluetoothBridgeWithState() {
            connectionStatus = statusMessage(for: fallbackBridge, state: state)
        } else if let state = allStates.first {
            connectionStatus = state.message
        } else {
            connectionStatus = LocalizedMessage("connection.status.searching")
        }
        refreshRuntimePermissionDiagnosis(trigger: "bluetooth_presentation")
    }
}
