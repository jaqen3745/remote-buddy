import CoreBluetooth
import Foundation

extension BluetoothRemoteBridge {
    func stopScan() {
        scanWatchdog.cancel()
        reconnectWakeMonitor.cancel()
        if let scanSubscription {
            MainActor.assumeIsolated { SharedBluetoothScanner.shared.unsubscribe(scanSubscription) }
        }
        scanSubscription = nil
        if ignoredUnrelatedDiscoveryCount > 0 {
            AppLogger.shared.write(
                "BLE DISCOVERY summary ignored_unrelated=\(ignoredUnrelatedDiscoveryCount)"
            )
            ignoredUnrelatedDiscoveryCount = 0
        }
    }

    var canRecoverRemoteWake: Bool {
        targetIdentifier != nil && BluetoothReconnectWakePolicy.canRecover(
            phase: lifecycle, shouldRun: shouldRun, suspended: systemSuspension.isSuspended
        )
    }

    /// Called only for activity routed to this saved remote's HID profile.
    func recoverAfterRemoteActivity(reason: String) {
        guard shouldRun, !systemSuspension.isSuspended else { return }
        // HID can arrive while a cached connect is already in flight.
        if !lifecycle.isReady { reconnectPolicy.recordRemoteActivity() }
        guard canRecoverRemoteWake, central?.state == .poweredOn else { return }
        AppLogger.shared.write("BLE WAKE RECOVERY trigger=\(reason) phase=\(lifecycle) result=retry_now")
        remoteWakeStartedAt = ProcessInfo.processInfo.systemUptime
        reconnectPolicy.reset(allowWaitingForWake: false)
        systemConnectedWakeGate.reset()
        startFreshConnectionCycle()
    }

    /// Recreate the central and proxy generation even when the system already
    /// owns the connection: the same CBPeripheral object can survive a retry.
    func recoverSystemConnectedRemote(reason: String) {
        guard canRecoverRemoteWake, let central, central.state == .poweredOn,
              let targetIdentifier else { return }
        let candidate = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
            .first(where: { $0.identifier == targetIdentifier })
        guard systemConnectedWakeGate.observeSystemConnected(candidate != nil),
              let candidate,
              acceptsCandidateIdentifier(candidate.identifier) else { return }
        let decision = VoiceRemoteAdmission.decide(identifier: candidate.identifier,
            targetIdentifier: targetIdentifier, advertisesVoiceService: true,
            name: candidate.name, advertisedName: nil, enabledFamilies: enabledFamilies,
            adoptUnidentifiedATVVAsT1: adoptUnidentifiedATVVAsT1())
        guard decision.isAdopted else {
            recordAdmissionRejection(
                identifier: candidate.identifier,
                decision: decision,
                source: "wake_system_connected",
                name: candidate.name
            )
            return
        }
        scheduleSystemConnectedWakeRecovery(reason: reason)
    }

    /// Delays attaching to a freshly system-connected remote briefly so `BTLEServer` can
    /// finish SMP encryption before Remote Buddy initiates `central.connect` and GATT discovery.
    func scheduleSystemConnectedWakeRecovery(reason: String) {
        reconnectPolicy.recordRemoteActivity()
        let expectedGeneration = lifecycle.generation
        let settleDelay = BluetoothReconnectWakePolicy.systemConnectedSettleDelay
        AppLogger.shared.write(
            "BLE WAKE RECOVERY trigger=\(reason) phase=\(lifecycle) " +
                "result=system_connected settle_ms=\(Int((settleDelay * 1_000).rounded()))"
        )
        stopScan()
        reconnectWorkItem?.cancel()
        remoteWakeStartedAt = ProcessInfo.processInfo.systemUptime
        weak var scheduledWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.canRecoverRemoteWake,
                  self.lifecycle.generation == expectedGeneration,
                  let scheduledWork,
                  self.reconnectWorkItem === scheduledWork
            else { return }
            self.reconnectWorkItem = nil
            self.reconnectPolicy.reset(allowWaitingForWake: false)
            self.systemConnectedSettleSatisfied = true
            self.startFreshConnectionCycle()
        }
        scheduledWork = work
        reconnectWorkItem = work
        scheduleReconnect(settleDelay, work)
    }

    /// Delays an ordinary discovery connect to a system-connected peripheral during reconnect
    /// so `BTLEServer` can finish SMP encryption even when triggered by backoff or `scanWatchdog`.
    func scheduleSettledDiscoveryAction(
        generation: UInt64,
        source: String,
        action: @escaping () -> Void
    ) {
        let settleDelay = BluetoothReconnectWakePolicy.systemConnectedSettleDelay
        AppLogger.shared.write(
            "BLE CONNECTING source=\(source) result=settling " +
                "generation=\(generation) settle_ms=\(Int((settleDelay * 1_000).rounded()))"
        )
        stopScan()
        reconnectWorkItem?.cancel()
        weak var scheduledWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.lifecycle == .scanning(generation),
                  self.peripheral == nil,
                  let scheduledWork,
                  self.reconnectWorkItem === scheduledWork
            else { return }
            self.reconnectWorkItem = nil
            action()
        }
        scheduledWork = work
        reconnectWorkItem = work
        scheduleReconnect(settleDelay, work)
    }

    func monitorRemoteWake() {
        guard canRecoverRemoteWake else { return }
        let generation = lifecycle.generation
        reconnectWakeMonitor.arm(isCurrent: { [weak self] in
            guard let self else { return false }
            return self.canRecoverRemoteWake && self.lifecycle.generation == generation
        }, checkConnected: { [weak self] in
            self?.recoverSystemConnectedRemote(reason: "system_connected_poll")
        })
    }

    func finishRemoteWakeRecovery(result: String) {
        guard let startedAt = remoteWakeStartedAt else { return }
        remoteWakeStartedAt = nil
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        AppLogger.shared.write("BLE WAKE RECOVERY phase=completed result=\(result) elapsed_ms=\(elapsed)")
    }

    func beginConnectionCycle() {
        guard shouldRun else { return }
        guard !systemSuspension.isSuspended else {
            systemSuspension.markConnectionCycleNeeded()
            return
        }
        guard central == nil else { return }
        generationCounter &+= 1
        let generation = generationCounter
        connectionTiming = DiagnosticTimeline(label: "BLE TIMING cycle=\(UUID().uuidString.prefix(8)) generation=\(generation)")
        connectionTiming?.mark("central_begin")
        lifecycle = .scanning(generation)
        let manager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: true]
        )
        central = manager
        centralGeneration = generation
        connectionTiming?.mark("central_created")
        if manager.state == .poweredOn {
            transientUnauthorizedRetryCount = 0
            discoverOrScan(using: manager, generation: generation)
        }
    }

    func discoverOrScan(using central: CBCentralManager, generation: UInt64) {
        guard shouldRun,
              !systemSuspension.isSuspended,
              self.central === central,
              lifecycle == .scanning(generation),
              central.state == .poweredOn
        else { return }
        resetPeripheral()
        ignoredUnrelatedDiscoveryCount = 0
        runDiscoverySequence(
            generation: generation,
            identifier: { (candidate: CBPeripheral) in candidate.identifier },
            name: { $0.name },
            cachedTarget: { identifier in
                central.retrievePeripherals(withIdentifiers: [identifier]).first
            },
            systemConnectedCandidates: {
                central.retrieveConnectedPeripherals(withServices: [serviceUUID])
            },
            performConnect: { [weak self, weak central] candidate, source in
                guard let self, let central, self.central === central else { return }
                self.connect(
                    candidate,
                    using: central,
                    generation: generation,
                    source: source.rawValue,
                    usesCachedTarget: source == .cachedTarget
                )
            },
            scan: {
                let wasScanning = scanSubscription != nil
                state = .scanning
                stopScan()
                scanSubscription = MainActor.assumeIsolated {
                    SharedBluetoothScanner.shared.subscribe { [weak self, weak central] advertisement in
                        guard let self, let central, self.central === central,
                              !self.systemSuspension.isSuspended,
                              self.lifecycle == .scanning(generation), self.peripheral == nil,
                              self.acceptsCandidateIdentifier(advertisement.identifier) else { return }
                        let serviceMatch = (advertisement.data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
                            .contains(self.serviceUUID) == true
                        let advertisedName = advertisement.data[CBAdvertisementDataLocalNameKey] as? String
                        let knownIdentifiers = Set(
                            self.settings.remoteDeviceProfiles.compactMap(\.bluetoothIdentifier)
                        )
                        guard BluetoothDiscoveryScanPolicy.shouldInspect(
                            identifier: advertisement.identifier,
                            targetIdentifier: self.targetIdentifier,
                            knownIdentifiers: knownIdentifiers,
                            advertisesVoiceService: serviceMatch,
                            advertisedName: advertisedName,
                            peripheralName: advertisement.name,
                            enabledFamilies: self.enabledFamilies
                        ) else {
                            self.ignoredUnrelatedDiscoveryCount &+= 1
                            return
                        }
                        let decision = VoiceRemoteAdmission.decide(identifier: advertisement.identifier,
                            targetIdentifier: self.targetIdentifier, advertisesVoiceService: serviceMatch,
                            name: advertisement.name, advertisedName: advertisement.name,
                            enabledFamilies: self.enabledFamilies,
                            adoptUnidentifiedATVVAsT1: self.adoptUnidentifiedATVVAsT1())
                        switch decision {
                        case .adoptSavedIdentity, .adoptRecognizedName:
                            break
                        case .ignore:
                            return
                        case .rejectForeignProduct, .rejectUnrecognizedName, .rejectUnnamed:
                            self.recordAdmissionRejection(
                                identifier: advertisement.identifier,
                                decision: decision,
                                source: "shared_scan",
                                name: advertisement.name
                            )
                            return
                        }
                        self.reconnectPolicy.recordRemoteActivity()
                        guard let candidate = central.retrievePeripherals(withIdentifiers: [advertisement.identifier]).first else { return }
                        _ = self.adopt(candidate, using: central, generation: generation, source: "shared_scan",
                            advertisesVoiceService: serviceMatch, advertisedName: advertisement.name)
                    }
                }
                scanWatchdog.arm(isCurrent: { [weak self, weak central] in
                    guard let self, let central else { return false }
                    return self.shouldRun && !self.systemSuspension.isSuspended &&
                        self.central === central && self.lifecycle == .scanning(generation) &&
                        self.peripheral == nil && central.state == .poweredOn
                }, rediscover: { [weak self, weak central] in
                    guard let self, let central else { return }
                    self.discoverOrScan(using: central, generation: generation)
                })
                if !wasScanning {
                    AppLogger.shared.write("BLE SCANNING")
                }
                monitorRemoteWake()
            }
        )
    }

    func runDiscoverySequence<Candidate>(
        generation: UInt64,
        identifier: (Candidate) -> UUID,
        name: (Candidate) -> String?,
        cachedTarget: (UUID) -> Candidate?,
        systemConnectedCandidates: () -> [Candidate],
        performConnect: @escaping (Candidate, BluetoothDiscoverySequence.Source) -> Void,
        scan: () -> Void
    ) {
        let alreadySettled = systemConnectedSettleSatisfied
        systemConnectedSettleSatisfied = false
        var cachedSystemConnected: [Candidate]?
        func resolveSystemConnected() -> [Candidate] {
            if let cachedSystemConnected {
                return cachedSystemConnected
            }
            let candidates = systemConnectedCandidates()
                .filter { acceptsCandidateIdentifier(identifier($0)) }
            if let targetIdentifier,
               !candidates.contains(where: { identifier($0) == targetIdentifier }) {
                _ = systemConnectedWakeGate.observeSystemConnected(false)
            }
            cachedSystemConnected = candidates
            return candidates
        }

        BluetoothDiscoverySequence.run(
            cachedTarget: { () -> Candidate? in
                guard reconnectPolicy.nextCachedTargetRetrievalPermission(),
                      let targetIdentifier else { return nil }
                return cachedTarget(targetIdentifier)
            },
            connectedCandidates: { () -> [Candidate] in
                let candidates = resolveSystemConnected()
                if !candidates.isEmpty {
                    AppLogger.shared.write(
                        "BLE SYSTEM CONNECTED CANDIDATES count=\(candidates.count) names=" +
                            candidates.map {
                                "\(AppLogger.deviceName(name($0)))[\(identifier($0))]"
                            }.joined(separator: ",")
                    )
                }
                return candidates
            },
            adopt: { (candidate: Candidate, source: BluetoothDiscoverySequence.Source) -> Bool in
                let candidateID = identifier(candidate)
                let candidateName = name(candidate)
                guard acceptsCandidateIdentifier(candidateID) else { return false }
                let decision = admitCandidate(
                    identifier: candidateID,
                    advertisesVoiceService: true,
                    name: candidateName,
                    advertisedName: nil
                )
                switch decision {
                case .adoptSavedIdentity, .adoptRecognizedName:
                    let isSystemConnected = source == .systemConnected ||
                        resolveSystemConnected().contains(where: { identifier($0) == candidateID })
                    if isSystemConnected { reconnectPolicy.recordRemoteActivity() }
                    let shouldSettle = BluetoothReconnectWakePolicy.shouldSettleSystemConnectedAttempt(
                        isSystemConnected: isSystemConnected,
                        consecutiveFailureCount: reconnectPolicy.consecutiveFailureCount,
                        alreadySettled: alreadySettled
                    )
                    if shouldSettle {
                        scheduleSettledDiscoveryAction(
                            generation: generation,
                            source: source.rawValue
                        ) {
                            performConnect(candidate, source)
                        }
                    } else {
                        performConnect(candidate, source)
                    }
                    return true
                case .ignore:
                    return false
                case .rejectForeignProduct, .rejectUnrecognizedName, .rejectUnnamed:
                    recordAdmissionRejection(
                        identifier: candidateID,
                        decision: decision,
                        source: source.rawValue,
                        name: candidateName
                    )
                    return false
                }
            },
            scan: scan
        )
    }

    /// Evaluates candidate admission and updates remote family flags.
    @discardableResult
    func admitCandidate(
        identifier: UUID,
        advertisesVoiceService: Bool,
        name: String?,
        advertisedName: String?
    ) -> VoiceRemoteAdmissionDecision {
        let decision = VoiceRemoteAdmission.decide(
            identifier: identifier,
            targetIdentifier: targetIdentifier,
            advertisesVoiceService: advertisesVoiceService,
            name: name,
            advertisedName: advertisedName,
            enabledFamilies: enabledFamilies,
            adoptUnidentifiedATVVAsT1: adoptUnidentifiedATVVAsT1()
        )
        switch decision {
        case .adoptSavedIdentity, .adoptRecognizedName:
            let cachedProfile = settings.remoteDeviceProfiles.first {
                $0.bluetoothIdentifier == identifier
            }
            let resolvedName = VoiceRemoteAdmission.resolvedName(
                advertisedName: advertisedName,
                peripheralName: name
            )
            if enabledFamilies.contains(.googleATVV),
               G9N9NProtocol.isCandidateName(resolvedName) ||
                   cachedProfile.map({ RemoteCatalog.descriptor(for: $0.model).protocolFamily == .googleATVV }) == true {
                candidateFamily = .googleATVV
            } else if enabledFamilies.contains(.t1Remote),
                      T1RemoteProtocol.isCandidateName(resolvedName) ||
                      cachedProfile.map({ RemoteCatalog.descriptor(for: $0.model).protocolFamily == .t1Remote }) == true ||
                      (adoptUnidentifiedATVVAsT1() &&
                          XiaomiVoiceRemoteNameMatcher.recognizedName(resolvedName) == nil) {
                candidateFamily = .t1Remote
            } else {
                candidateFamily = .xiaomi
            }
        default:
            break
        }
        return decision
    }

    /// 三条发现路径——已保存标识、系统已连接设备、扫描广播——**必须共用这一份判定**。
    /// 分成三份写就会出现「某条路径漏掉/误收」这类只在特定配对状态下复现的缺陷。
    @discardableResult
    func adopt(
        _ candidate: CBPeripheral,
        using central: CBCentralManager,
        generation: UInt64,
        source: String,
        advertisesVoiceService: Bool,
        advertisedName: String?,
        usesCachedTarget: Bool = false
    ) -> Bool {
        let decision = admitCandidate(
            identifier: candidate.identifier,
            advertisesVoiceService: advertisesVoiceService,
            name: candidate.name,
            advertisedName: advertisedName
        )
        switch decision {
        case .adoptSavedIdentity, .adoptRecognizedName:
            connect(
                candidate,
                using: central,
                generation: generation,
                source: source,
                usesCachedTarget: usesCachedTarget
            )
            return true
        case .ignore:
            return false
        case .rejectForeignProduct, .rejectUnrecognizedName, .rejectUnnamed:
            recordAdmissionRejection(
                identifier: candidate.identifier,
                decision: decision,
                source: source,
                name: candidate.name
            )
            return false
        }
    }

    func recordAdmissionRejection(
        identifier: UUID,
        decision: VoiceRemoteAdmissionDecision,
        source: String,
        name: String?
    ) {
        let permanent: Bool
        if case .rejectForeignProduct = decision {
            permanent = true
            guard rejectedIdentifiers.insert(identifier).inserted else { return }
        } else {
            permanent = false
            let now = nowUptime()
            let key = "\(identifier.uuidString)|\(decision.logReason)"
            if let lastLoggedAt = transientRejectionLoggedAt[key],
               now - lastLoggedAt < Self.transientRejectionLogCooldown {
                return
            }
            if transientRejectionLoggedAt.count >= 64 {
                transientRejectionLoggedAt = transientRejectionLoggedAt.filter {
                    now - $0.value < Self.transientRejectionLogCooldown
                }
            }
            transientRejectionLoggedAt[key] = now
        }
        AppLogger.shared.write(
            "BLE REJECTED reason=\(decision.logReason) source=\(source) permanent=\(permanent) " +
                "peripheral=\(identifier) name=\(AppLogger.deviceName(name))"
        )
    }

    /// 明确记录并永久拒绝一台非目标产品设备，此后本桥不再尝试连接它。
    func reject(_ candidate: CBPeripheral, reason: String, source: String) {
        guard rejectedIdentifiers.insert(candidate.identifier).inserted else { return }
        AppLogger.shared.write(
            "BLE REJECTED reason=\(reason) source=\(source) permanent=true peripheral=\(candidate.identifier) name=\(AppLogger.deviceName(candidate.name))"
        )
    }

    func connect(
        _ candidate: CBPeripheral,
        using central: CBCentralManager,
        generation: UInt64,
        source: String,
        usesCachedTarget: Bool = false
    ) {
        guard shouldRun,
              !systemSuspension.isSuspended,
              self.central === central,
              peripheral == nil,
              lifecycle == .scanning(generation)
        else { return }
        stopScan()
        peripheral = candidate
        currentAttemptUsesCachedTarget = usesCachedTarget
        if !usesCachedTarget || candidate.state == .connected { reconnectPolicy.recordRemoteActivity() }
        let proxy = BluetoothRemotePeripheralDelegateProxy(generation: generation, owner: self)
        peripheralDelegateProxy = proxy
        candidate.delegate = proxy
        lifecycle = .connecting(generation)
        state = .connecting
        startConnectionTimeout(generation: generation)
        connectionTiming?.mark("connect source=\(source)")
        central.connect(candidate, options: nil)
        AppLogger.shared.write("BLE CONNECTING source=\(source) peripheral=\(candidate.identifier) name=\(AppLogger.deviceName(candidate.name))")
    }

    func resetPeripheral(reason: BluetoothVoiceStopReason = .peripheralReset) {
        acknowledgedWrites.reset()
        unacknowledgedWrites.reset()
        disconnectWatchdog.cancel()
        stopBatteryPolling(reason: "peripheral_reset")
        deviceInformation = RemoteDeviceInformation()
        peripheral?.delegate = nil
        peripheral = nil
        peripheralDelegateProxy = nil
        requestedReconnectDelay = nil
        transmitCharacteristic = nil
        audioCharacteristic = nil
        controlCharacteristic = nil
        batteryCharacteristic = nil
        batteryStatusCharacteristic = nil
        vendorTVControlCharacteristic = nil
        batteryLevelNeedsPolling = false
        batteryStatusNeedsPolling = false
        hasObservedBatteryLevel = false
        lastObservedBatteryLevel = nil
        hasObservedPowerState = false
        lastObservedPowerState = nil
        subscribedUUIDs.removeAll()
        connectionTimeoutWorkItem?.cancel()
        connectionTimeoutWorkItem = nil
        initializationTimeoutWorkItem?.cancel()
        initializationTimeoutWorkItem = nil
        cancelCapabilitiesRetry()
        capabilitiesRequested = false
        capabilitiesConfirmed = false
        modelFormatResolved = false
        googleReadiness = G9N9NReadiness()
        t1Readiness = T1RemoteReadiness()
        candidateFamily = .xiaomi
        identifiedModel = nil
        googleModelNumberUnavailableReason = nil
        reportedHIDIdentity = nil
        capabilities = Self.defaultCapabilities
        prefersCaptureModeMicrophoneOpen = false
        atvvExperiment = .control
        probeAudioPacketCount = 0
        currentAttemptUsesCachedTarget = false
        resetSession(reason: reason)
        audioDecoder.reset(peripheral: true)
    }

    func isCurrent(_ candidate: CBPeripheral) -> Bool {
        guard let peripheral else { return false }
        return peripheral === candidate
    }

    func currentGeneration() -> UInt64? {
        lifecycle.generation
    }

    func startInitializationTimeout(generation: UInt64) {
        initializationTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.currentGeneration() == generation,
                  self.lifecycle == .discovering(generation) ||
                    self.lifecycle == .awaitingCapabilities(generation)
            else { return }
            let timeoutKey: String
            if self.candidateFamily == .googleATVV && !self.googleReadiness.identityConfirmed {
                timeoutKey = "google.remote.unconfirmed_identity"
            } else if self.candidateFamily == .t1Remote && self.capabilitiesConfirmed && !self.t1Readiness.identityConfirmed {
                timeoutKey = "t1.remote.unconfirmed_identity"
            } else {
                timeoutKey = "connection.error.voice_service_timeout"
            }
            self.failInitialization(LocalizedMessage(timeoutKey))
        }
        initializationTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func startDisconnectTimeout() {
        guard case let .disconnecting(generation) = lifecycle else { return }
        disconnectWatchdog.arm(isCurrent: { [weak self] in
            self?.shouldRun == true && self?.lifecycle == .disconnecting(generation)
        }, onTimeout: { [weak self] in
            guard let self else { return }
            AppLogger.shared.write("BLE DISCONNECT TIMEOUT")
            self.finishAttempt(reconnectAfter: self.requestedReconnectDelay ?? 0.5)
        })
    }

    func startConnectionTimeout(generation: UInt64) {
        connectionTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.currentGeneration() == generation,
                  self.lifecycle == .connecting(generation)
            else { return }
            let peripheralState = self.peripheral.map { String($0.state.rawValue) } ?? "none"
            AppLogger.shared.write(
                "BLE CONNECT TIMEOUT phase=\(self.lifecycle) generation=\(generation) " +
                    "peripheral_state=\(peripheralState) " +
                    "cached_target=\(self.currentAttemptUsesCachedTarget)"
            )
            self.connectionTimeoutWorkItem = nil
            self.scheduleReconnect(bypassCachedTarget: self.currentAttemptUsesCachedTarget, connectionTimedOut: true)
        }
        connectionTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func publishReconnectingState() {
        // Keep the actionable failure visible until the next connection attempt starts.
        if case .failed = state { return }
        state = .reconnecting
    }

    func scheduleReconnect(bypassCachedTarget: Bool = false, connectionTimedOut: Bool = false) {
        guard shouldRun else { return }
        if !lifecycle.isReady {
            systemConnectedWakeGate.recordUnreadyFailure()
        }
        guard !systemSuspension.isSuspended else {
            disconnectWatchdog.cancel()
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            if let central, let peripheral {
                central.cancelPeripheralConnection(peripheral)
            }
            finishAttempt(reconnectAfter: 0)
            return
        }
        reconnectWorkItem?.cancel()
        // Only count failures toward the blind-cached pause budget when the attempt itself came from `.cachedTarget`.
        let delay = nextAutomaticReconnectDelay(
            bypassCachedTarget: bypassCachedTarget || currentAttemptUsesCachedTarget,
            failedCachedTargetAttempt: currentAttemptUsesCachedTarget,
            connectionTimedOut: connectionTimedOut
        )
        publishReconnectingState()
        if let central, let peripheral {
            if peripheral.state != .disconnected {
                requestedReconnectDelay = delay
                lifecycle = .disconnecting(lifecycle.generation ?? generationCounter)
                central.cancelPeripheralConnection(peripheral)
                startDisconnectTimeout()
                return
            }
            // Defensively cancel any pending local CoreBluetooth connection attempt before entering backoff.
            central.cancelPeripheralConnection(peripheral)
        }
        finishAttempt(reconnectAfter: delay)
    }

    /// Rebuild the central after a transient wake-time `.unauthorized` report.
    /// Uses a short fixed backoff separate from `reconnectPolicy` so a stale
    /// manager state cannot consume the normal reconnect budget.
    func scheduleTransientUnauthorizedRetry() {
        guard shouldRun else { return }
        guard !systemSuspension.isSuspended else {
            systemSuspension.markConnectionCycleNeeded()
            return
        }
        guard transientUnauthorizedRetryCount < Self.maximumTransientUnauthorizedRetries else {
            AppLogger.shared.write(
                "BLE CENTRAL transient_unauthorized exhausted " +
                    "count=\(transientUnauthorizedRetryCount)"
            )
            state = .bluetoothUnavailable(LocalizedMessage(BluetoothStatusKeys.permissionDenied))
            return
        }

        transientUnauthorizedRetryCount += 1
        let attempt = transientUnauthorizedRetryCount
        // 0.15s / 0.3s / 0.6s / 1.2s (~2.25s total): enough for CoreBluetooth/TCC to settle after wake while
        // still near-instant from the user's perspective.
        let delay = 0.15 * pow(2, Double(attempt - 1))
        reconnectWorkItem?.cancel()
        publishReconnectingState()
        weak var scheduledWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.lifecycle == .stopped,
                  self.central == nil,
                  let scheduledWork,
                  self.reconnectWorkItem === scheduledWork
            else { return }
            self.reconnectWorkItem = nil
            self.startFreshConnectionCycle()
        }
        scheduledWork = work
        reconnectWorkItem = work
        AppLogger.shared.write(
            "BLE CENTRAL transient_unauthorized retry attempt=\(attempt) " +
                "delay_ms=\(Int((delay * 1_000).rounded()))"
        )
        scheduleReconnect(delay, work)
    }

    func nextAutomaticReconnectDelay(
        bypassCachedTarget: Bool,
        failedCachedTargetAttempt: Bool,
        pauseCachedTarget: Bool = false,
        connectionTimedOut: Bool = false
    ) -> TimeInterval {
        if pauseCachedTarget {
            reconnectPolicy.pauseCachedTargetRetrieval()
        }
        let delay = reconnectPolicy.nextAutomaticDelay(
            bypassCachedTarget: bypassCachedTarget || pauseCachedTarget,
            failedCachedTargetAttempt: failedCachedTargetAttempt && !pauseCachedTarget,
            connectionTimedOut: connectionTimedOut,
            jitterUnit: Double.random(in: 0 ... 1)
        )
        let cachedIdentifierBypassed = targetIdentifier != nil &&
            !reconnectPolicy.allowsCachedTargetRetrieval
        let cachedPaused = targetIdentifier != nil && reconnectPolicy.isCachedTargetPaused
        let pauseReason = reconnectPolicy.cachedTargetPauseReason?.diagnosticName ?? "none"
        AppLogger.shared.write(
            "BLE RECONNECT scheduled failure_count=\(reconnectPolicy.consecutiveFailureCount) " +
                "delay_ms=\(Int((delay * 1_000).rounded())) " +
                "cached_identifier_bypassed=\(cachedIdentifierBypassed) " +
                "cached_failures=\(reconnectPolicy.cachedTargetFailureCount) " +
                "cached_paused=\(cachedPaused) " +
                "pause_reason=\(pauseReason) " +
                "waiting_for_wake=\(reconnectPolicy.cachedTargetPauseReason == .automaticTimeouts)"
        )
        return delay
    }

    func reconnectDelayAfterFailure(
        bypassCachedTarget: Bool,
        pauseCachedTarget: Bool = false,
        connectionTimedOut: Bool = false
    ) -> TimeInterval? {
        guard shouldRun else { return nil }
        guard !systemSuspension.isSuspended else {
            systemSuspension.markConnectionCycleNeeded()
            return 0
        }
        return requestedReconnectDelay ?? nextAutomaticReconnectDelay(
            bypassCachedTarget: bypassCachedTarget,
            failedCachedTargetAttempt: currentAttemptUsesCachedTarget,
            pauseCachedTarget: pauseCachedTarget,
            connectionTimedOut: connectionTimedOut
        )
    }

    func finishAttempt(reconnectAfter delay: TimeInterval?, stopReason: BluetoothVoiceStopReason = .peripheralReset) {
        finishRemoteWakeRecovery(result: "interrupted")
        let finishedGeneration = lifecycle.generation ?? generationCounter
        stopScan()
        requestedReconnectDelay = nil
        resetPeripheral(reason: stopReason)

        guard shouldRun, let delay else {
            central?.delegate = nil
            central = nil
            centralGeneration = nil
            lifecycle = .stopped
            return
        }

        guard !systemSuspension.isSuspended else {
            central?.delegate = nil
            central = nil
            centralGeneration = nil
            systemSuspension.markConnectionCycleNeeded()
            lifecycle = .stopped
            publishReconnectingState()
            AppLogger.shared.write(
                "BLE RECONNECT deferred reason=system_suspended"
            )
            return
        }

        publishReconnectingState()
        lifecycle = .waitingReconnect(finishedGeneration)
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRun,
                  !self.systemSuspension.isSuspended,
                  self.lifecycle == .waitingReconnect(finishedGeneration)
            else { return }
            self.reconnectWorkItem = nil
            self.startFreshConnectionCycle()
        }
        reconnectWorkItem = work
        scheduleReconnect(delay, work)
        monitorRemoteWake()
    }
}
