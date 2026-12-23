import Foundation

/// Protocol comparisons for one explicitly chosen HID 0x011B remote, each changing a single
/// variable from `control`. See docs/g9n9n-atvv-experiment.md.
enum ATVVExperiment: String, CaseIterable, Sendable {
    case control
    case onRequest = "on_request"
    case pressToTalk = "press_to_talk"
    case captureOpen = "capture_open"
    case withoutCapabilities = "no_get_caps"

    /// `GET_CAPS`. The last byte is the interaction models offered to the remote (spec 1.0 §3).
    /// `nil` sends nothing and leaves the connection unready.
    var capabilitiesRequest: Data? {
        switch self {
        case .control, .captureOpen: ATVVProtocol.getCapabilitiesV10
        case .onRequest: Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x00])
        case .pressToTalk: Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x01])
        case .withoutCapabilities: nil
        }
    }

    /// On-request (`08`) and PTT (`AUDIO_START 01`) presses do not end when the button is released.
    var acceptsTogglePresses: Bool { self == .onRequest || self == .pressToTalk }

    var localizationKey: String { "warm_mic.experiment.\(rawValue)" }
}

extension AppSettings {
    private static let atvvExperimentsKey = "atvvExperimentsByBluetoothIdentifier"

    func atvvExperiment(forBluetoothIdentifier identifier: UUID?) -> ATVVExperiment {
        guard let identifier,
              let stored = defaults.dictionary(forKey: Self.atvvExperimentsKey)?[identifier.uuidString] as? String
        else { return .control }
        return ATVVExperiment(rawValue: stored) ?? .control
    }

    func setATVVExperiment(_ experiment: ATVVExperiment, forBluetoothIdentifier identifier: UUID) {
        var stored = defaults.dictionary(forKey: Self.atvvExperimentsKey) ?? [:]
        if experiment == .control {
            stored.removeValue(forKey: identifier.uuidString)
        } else {
            stored[identifier.uuidString] = experiment.rawValue
        }
        objectWillChange.send()
        defaults.set(stored, forKey: Self.atvvExperimentsKey)
    }
}

extension BridgeAppModel {
    /// The interaction model is negotiated once per connection, so a new choice reconnects.
    func setATVVExperiment(_ experiment: ATVVExperiment, forBluetoothIdentifier identifier: UUID) {
        guard settings.atvvExperiment(forBluetoothIdentifier: identifier) != experiment else { return }
        warmMic?.stop(reason: "experiment_changed")
        settings.setATVVExperiment(experiment, forBluetoothIdentifier: identifier)
        AppLogger.shared.write("ATVV EXPERIMENT selected=\(experiment.rawValue)")
        connections.bridges[identifier]?.reconnectNow()
    }
}

extension BluetoothRemoteBridge {
    /// Read once, when the connection asks for capabilities.
    func selectedATVVExperiment() -> ATVVExperiment {
        guard candidateFamily == .googleATVV,
              deviceInformation.hidVersion == nil || deviceInformation.hidVersion == 0x011B
        else { return .control }
        return settings.atvvExperiment(forBluetoothIdentifier: deviceIdentifier)
    }

    /// Listens without `GET_CAPS`: nothing is written or decoded, and the bridge never gets ready.
    func beginCapabilitiesProbe(generation: UInt64) {
        capabilitiesRequested = true
        initializationTimeoutWorkItem?.cancel()
        initializationTimeoutWorkItem = nil
        lifecycle = .awaitingCapabilities(generation)
        state = .discovering
        AppLogger.shared.write("ATVV EXPERIMENT variant=no_get_caps probe_only=true")
    }

    func recordProbeControl(_ bytes: [UInt8]) {
        let payload = bytes.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " ")
        AppLogger.shared.write("ATVV EXPERIMENT probe control=\(payload)")
    }

    func recordProbeAudio(_ data: Data) {
        probeAudioPacketCount += 1
        guard probeAudioPacketCount == 1 || probeAudioPacketCount % 50 == 0 else { return }
        AppLogger.shared.write("ATVV EXPERIMENT probe audio_packets=\(probeAudioPacketCount) bytes=\(data.count)")
    }
}
