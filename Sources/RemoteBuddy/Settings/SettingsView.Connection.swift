import AppKit
import Combine
import CoreBluetooth
import SwiftUI
import UniformTypeIdentifiers

extension SettingsView {
    var connectionPage: some View {
        settingsPage {
            HStack(spacing: 16) {
                PageHeader(
                    title: localization.text("connection.page.title"),
                    linkTitle: localization.text("connection.action.device_comparison"),
                    linkDestination: AppLinks.hardwareFAQ(for: localization.locale),
                    linkAccessibilityIdentifier: "connection.device-comparison-link"
                )
                Spacer()
                Button {
                    SettingsPageBehavior.beginDeviceSetup(settings: settings)
                } label: {
                    Label(localization.text("connection.action.add_device"), systemImage: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                }
                .compatibilityButtonStyle(.prominent)
                .controlSize(.large)
                .disabled(model.isStreaming)
            }
        } content: {
            CompatibilityGlassContainer(spacing: 14) {
                let profiles = sortedRemoteProfiles
                VStack(spacing: 16) {
                    if let runtimeIssue = model.runtimePermissionIssue {
                        runtimePermissionIssuePanel(runtimeIssue)
                    }
                    if profiles.isEmpty {
                        ContentUnavailableView(
                            localization.text("connection.empty.title"),
                            systemImage: "appletvremote.gen4",
                            description: Text(localization.text("connection.empty.detail"))
                        )
                        .frame(maxWidth: .infinity, minHeight: 240)
                    }
                    ForEach(profiles) { profile in
                        connectionDeviceGroup(profile)
                    }
                }
            }
        }
        .confirmationDialog(localization.text("remote.remove.confirm_title"),
                            isPresented: $isRemoteRemovalPresented,
                            presenting: remoteRemovalProfile) { profile in
            Button(localization.text("remote.remove.action"), role: .destructive) {
                _ = model.removeRemoteDevice(profile.id)
                remoteRemovalProfile = nil
            }
            Button(localization.text("common.action.cancel"), role: .cancel) {
                remoteRemovalProfile = nil
            }
        } message: { profile in
            Text(LocalizedMessage("remote.remove.confirm_detail", arguments: [remoteDisplayName(profile)]).text(using: localization))
        }
        .sheet(item: $remoteAliasEditingProfile) { profile in
            RemoteAliasEditorSheet(
                profile: profile,
                defaultName: remoteModelName(profile)
            ) { alias in
                settings.updateRemoteProfileCustomName(profile.id, name: alias)
            }
            .environmentObject(localization)
        }
        .onAppear {
            model.refreshVoiceKeyCompatibilityWarning()
            if settings.g9n9nBluetoothLogRecoveryEnabled {
                model.refreshBluetoothLoggingProfileStatus()
            }
            if permissionOverrides == nil {
                model.refreshRuntimePermissionDiagnosis(trigger: "settings_connection_appear")
            }
        }
    }

    func voiceKeyCompatibilityWarningPanel(
        _ warning: VoiceKeyCompatibilityWarning
    ) -> some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(localization.text("connection.voice_key_compatibility.title"))
                        .font(.system(size: 13, weight: .semibold))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }

                Text(LocalizedMessage(warning.messageKey).text(using: localization))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(localization.text("connection.voice_key_compatibility.recheck")) {
                    model.recheckRemoteInput()
                }
                .compatibilityButtonStyle(.standard)
            }
        }
    }

    func runtimePermissionIssuePanel(_ issue: RuntimePermissionIssue) -> some View {
        let canRelaunch = model.canRelaunchApplication
        let titleText: String
        let detailText: String
        switch issue {
        case .permissionDesynced:
            titleText = localization.text("permission.desync.banner.title")
            detailText = localization.text(
                canRelaunch ? "permission.desync.banner.detail.with_restart" : "permission.desync.banner.detail"
            )
        case .bluetoothPermissionDenied:
            titleText = localization.text("onboarding.remote.bluetooth_denied.title")
            detailText = localization.text("onboarding.remote.bluetooth_denied.detail")
        case .inputMonitoringPermissionDenied:
            titleText = localization.text("onboarding.remote.input_not_permitted.title")
            detailText = localization.text("onboarding.remote.input_not_permitted.detail")
        case .postEventAccessRestricted:
            titleText = localization.text("permission.post_event_restricted.banner.title")
            detailText = localization.text(KeyboardPermissionSettings.current.postEventSetupDetailKey)
        case let .bluetoothUnavailable(statusKey):
            titleText = LocalizedMessage(statusKey).text(using: localization)
            detailText = localization.text("onboarding.remote.bluetooth_unavailable.detail")
        }

        return GlassPanel {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(titleText)
                        .font(.system(size: 13, weight: .semibold))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }

                Text(detailText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    switch issue {
                    case .permissionDesynced, .postEventAccessRestricted:
                        Button(localization.text("permission.desync.action.open_settings")) {
                            openSettingsURL(issue.preferredPrivacySettingsURLString)
                        }
                        .compatibilityButtonStyle(.prominent)
                        if canRelaunch {
                            Button(localization.text("permission.desync.action.restart")) {
                                isPermissionRelaunchConfirmationPresented = true
                            }
                            .compatibilityButtonStyle(.standard)
                        }
                    case .bluetoothPermissionDenied, .inputMonitoringPermissionDenied:
                        Button(localization.text("permission.action.open_settings")) {
                            openSettingsURL(issue.preferredPrivacySettingsURLString)
                        }
                        .compatibilityButtonStyle(.standard)
                    case .bluetoothUnavailable:
                        Button(localization.text("onboarding.remote.open_bluetooth")) {
                            openSettingsURL(issue.preferredPrivacySettingsURLString)
                        }
                        .compatibilityButtonStyle(.standard)
                    }

                    Button(localization.text("permission.desync.action.recheck")) {
                        model.recheckRemoteInput()
                    }
                    .compatibilityButtonStyle(.standard)
                }
            }
        }
    }

    private func connectionDeviceGroup(_ profile: RemoteDeviceProfile) -> some View {
        let connectionState = model.remoteConnectionDisplayState(for: profile.id)
        let isSelectedMultiDevice = settings.remoteDeviceProfiles.count > 1 &&
            settings.selectedRemoteProfileID == profile.id
        return GlassPanel {
            HStack(alignment: .top, spacing: 24) {
                VStack(spacing: 14) {
                    connectionRemotePhotoStage(profile)
                    remoteDeviceIdentityHeader(profile)
                    Divider()
                        .padding(.top, 2)
                    connectionDeviceActions(profile, connectionState: connectionState)
                }
                .frame(width: 232)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    if model.runtimePermissionIssue == nil {
                        if connectionState == .waitingForWake {
                            waitingForWakeNotice
                        } else if connectionState == .connectionFailed {
                            connectionFailedNoticePanel(for: profile)
                        }
                    }
                    let descriptor = RemoteCatalog.descriptor(for: profile.model)
                    connectionAudioSettingsCard(
                        for: profile,
                        supportsSmartToggleVoiceButton: descriptor.supportsSmartToggleVoiceButton
                    )
                    let hardwareInformation = profile.bluetoothIdentifier.flatMap { model.remoteDeviceInformation[$0] }
                    let supportMode = descriptor.supportsBluetoothLogKeyRecovery ? profile.effectiveHIDInputMode : nil
                    connectionHardwareCard(
                        information: hardwareInformation,
                        supportMode: supportMode,
                        vendorGATTButtonObserved: model.vendorGATTButtonObservedProfileIDs.contains(profile.id)
                    )
                    if let usageGuide = ConnectionDeviceUsageGuide.make(
                        for: profile,
                        voiceAutoStopDuration: settings.voiceAutoStopDuration
                    ) {
                        ConnectionDeviceUsageSection(guide: usageGuide)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .overlay {
            if isSelectedMultiDevice {
                RoundedRectangle(cornerRadius: AppTheme.outerCornerRadius, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.45), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func connectionAudioSettingsCard(
        for profile: RemoteDeviceProfile,
        supportsSmartToggleVoiceButton: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(localization.text("audio.gain.title")).font(.headline)
                HStack(spacing: 12) {
                    Slider(value: Binding(get: { settings.gainDB(for: profile.id) },
                        set: { settings.setGainDB($0, for: profile.id) }), in: 0...24, step: 1)
                        .disabled(model.isStreaming)
                    Text("\(Int(settings.gainDB(for: profile.id))) dB")
                        .font(.system(.body, design: .monospaced)).frame(width: 54, alignment: .trailing)
                }
                Text(localization.text("audio.gain.help"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if supportsSmartToggleVoiceButton {
                Divider()
                let voiceMode = profile.effectiveVoiceButtonMode
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(localization.text("connection.g9n9n.voice_button_mode.title"))
                            .font(.headline)
                        Spacer(minLength: 12)
                        RemoteVoiceButtonModeSelector(
                            selection: settings.voiceButtonMode(for: profile.id),
                            isDisabled: model.isVoiceConfigurationBusy || model.warmMic != nil
                        ) { selectedMode in
                            settings.setVoiceButtonMode(selectedMode, for: profile.id)
                        }
                    }
                    Text(localization.text(
                        voiceMode == .smartToggle
                            ? "connection.g9n9n.voice_button_mode.smart_toggle_help"
                            : "connection.g9n9n.voice_button_mode.hold_help"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if profile.model == .chromecastVoiceRemote,
                   let identifier = profile.bluetoothIdentifier,
                   model.remoteDeviceInformation[identifier]?.hidVersion == 0x011B ||
                   model.warmMic?.profileID == profile.id ||
                   settings.atvvExperiment(forBluetoothIdentifier: identifier) != .control {
                    Divider()
                    warmMicControls(profile)
                    atvvExperimentPicker(identifier)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    private var waitingForWakeNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(localization.text("connection.device.waiting_for_wake.title"))
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "moon.zzz.fill")
                    .foregroundStyle(.secondary)
            }

            Text(SettingsPageBehavior.waitingForWakeDetail(using: localization))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    private func warmMicControls(_ profile: RemoteDeviceProfile) -> some View {
        let enabled = model.warmMic?.profileID == profile.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(localization.text("warm_mic.title"), systemImage: enabled ? "mic.fill" : "mic")
                    .font(.headline)
                Spacer()
                Button(localization.text(enabled ? "warm_mic.stop" : "warm_mic.start")) {
                    if enabled { model.warmMic?.stop(reason: "settings") }
                    else { model.startWarmMic(for: profile.id) }
                }
                .disabled(!enabled && (model.warmMic != nil || model.isVoiceConfigurationBusy ||
                    !settings.showStatusBarIcon || settings.selectedRemoteProfileID != profile.id ||
                    !model.isRemoteConnected(profile.id) || !inputMonitoringGranted || !accessibilityGranted))
            }
            Text(localization.text(settings.showStatusBarIcon ? "warm_mic.help" : "warm_mic.indicator_required"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func atvvExperimentPicker(_ identifier: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(localization.text("warm_mic.experiment.title"), selection: Binding(
                get: { settings.atvvExperiment(forBluetoothIdentifier: identifier) },
                set: { model.setATVVExperiment($0, forBluetoothIdentifier: identifier) }
            )) {
                ForEach(ATVVExperiment.allCases, id: \.self) { experiment in
                    Text(localization.text(experiment.localizationKey)).tag(experiment)
                }
            }
            .pickerStyle(.menu)
            .disabled(model.warmMic != nil || model.isVoiceConfigurationBusy)
            Text(localization.text("warm_mic.experiment.help"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectionFailedNoticePanel(for profile: RemoteDeviceProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(localization.text("connection.device.connection_failed.title"))
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }

            Text(localization.text("connection.device.connection_failed.detail"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                if SettingsPageBehavior.showsReconnectAction(for: profile) {
                    Button(localization.text("connection.action.reconnect")) {
                        model.selectRemoteProfile(profile.id)
                        model.reconnect()
                    }
                    .compatibilityButtonStyle(.prominent)
                    .disabled(model.isStreaming)
                }
                Button(localization.text("onboarding.remote.open_bluetooth")) {
                    openSettingsURL("x-apple.systempreferences:com.apple.BluetoothSettings")
                }
                .compatibilityButtonStyle(.standard)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.32), lineWidth: 1)
        }
    }

    private func connectionHardwareCard(
        information: RemoteDeviceInformation?,
        supportMode: RemoteHIDInputMode?,
        vendorGATTButtonObserved: Bool = false
    ) -> some View {
        let groups = Self.connectionDeviceReadings(information, localization: localization)
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(groups, id: \.0) { heading, readings in
                VStack(alignment: .leading, spacing: 7) {
                    Text(localization.text(heading))
                        .font(.subheadline.weight(.semibold))
                    connectionDeviceInformation(readings)
                }
            }
            if supportMode != nil {
                Divider()
            }
            if let supportMode {
                connectionIntegrationModeRow(
                    for: supportMode,
                    vendorGATTButtonObserved: vendorGATTButtonObserved
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    static func connectionDeviceReadings(
        _ information: RemoteDeviceInformation?,
        localization: LocalizationStore
    ) -> [(String, [(String, String)])] {
        let manufacturer: String = switch information?.manufacturerReading ?? .notRead {
        case .notRead: localization.text("connection.device.manufacturer.unread")
        case .notFound: localization.text("connection.device.manufacturer.not_found")
        case let .value(name): name
        }
        let groups: [(String, [(String, String?)])] = [
            ("connection.device.group.identity", [
                ("connection.device.model", information?.modelNumber),
                ("connection.device.manufacturer", manufacturer),
                ("connection.device.identity", information?.identityValue),
            ]),
            ("connection.device.group.versions", [
                ("connection.device.firmware", information?.firmwareRevision),
                ("connection.device.hardware", information?.hardwareRevision),
                ("connection.device.software", information?.softwareRevision),
                ("connection.device.hid_version", information?.hidVersionValue),
            ]),
            ("connection.device.group.voice", [
                ("connection.device.protocol", information?.protocolVersion),
                ("connection.device.audio", information?.audioFormat),
                ("connection.device.frame_size", information?.capabilities.map { capabilities in
                    LocalizedMessage("connection.device.frame_bytes", arguments: [String(capabilities.frameSize)])
                        .text(using: localization)
                }),
            ]),
        ]
        return groups.compactMap { heading, rows in
            let available = rows.compactMap { key, value in value.map { (key, $0) } }
            return available.isEmpty ? nil : (heading, available)
        }
    }

    private func connectionDeviceInformation(_ available: [(String, String)]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)],
            alignment: .leading,
            spacing: 10
        ) {
            ForEach(available, id: \.0) { key, value in
                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text(key))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(value)
                        .font(.system(size: 12, weight: .medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(value)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func integrationModeValueKey(
        for mode: RemoteHIDInputMode,
        vendorGATTButtonObserved: Bool
    ) -> String {
        switch (mode, vendorGATTButtonObserved) {
        case (.full, false):
            "connection.g9n9n.integration.native_hid"
        case (.full, true):
            "connection.g9n9n.integration.native_hid_with_gatt"
        case (.bluetoothLogRecovery, false):
            "connection.g9n9n.integration.btle_log_profile"
        case (.bluetoothLogRecovery, true):
            "connection.g9n9n.integration.btle_log_profile_with_gatt"
        }
    }

    private func connectionIntegrationModeRow(
        for mode: RemoteHIDInputMode,
        vendorGATTButtonObserved: Bool
    ) -> some View {
        let valueKey = Self.integrationModeValueKey(
            for: mode,
            vendorGATTButtonObserved: vendorGATTButtonObserved
        )
        let isBluetoothLogInactive = mode == .bluetoothLogRecovery &&
            (!settings.g9n9nBluetoothLogRecoveryEnabled ||
                model.bluetoothLoggingProfileStatus != .installed ||
                model.btleServerLogRedactedObserved)
        return HStack(alignment: .center, spacing: 8) {
            Text(localization.text("connection.device.button_integration"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(localization.text(valueKey))
                .font(.system(size: 12, weight: .medium))
                .textSelection(.enabled)
            if isBluetoothLogInactive {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(localization.text("connection.g9n9n.btle_log_inactive_warning"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func connectionDeviceActions(
        _ profile: RemoteDeviceProfile,
        connectionState: RemoteConnectionDisplayState
    ) -> some View {
        let emphasizeReconnect = connectionState == .connectionFailed || connectionState == .disconnected
        let reconnectTint: Color = connectionState == .connectionFailed ? .orange : .accentColor
        VStack(spacing: 8) {
            if SettingsPageBehavior.showsReconnectAction(for: profile) {
                ConnectionActionChipButton(
                    title: localization.text("connection.action.reconnect"),
                    systemImage: "arrow.clockwise",
                    tint: reconnectTint,
                    isEmphasized: emphasizeReconnect,
                    isDisabled: model.isStreaming
                ) {
                    model.selectRemoteProfile(profile.id)
                    model.reconnect()
                }
            }
            ConnectionSubtleDestructiveButton(
                title: localization.text("remote.remove.action"),
                systemImage: "trash",
                isDisabled: model.isVoiceConfigurationBusy
            ) {
                remoteRemovalProfile = profile
                isRemoteRemovalPresented = true
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func connectionRemotePhotoStage(_ profile: RemoteDeviceProfile) -> some View {
        VStack {
            connectionRemotePhoto(profile)
        }
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(
            Color.primary.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.secondary.opacity(0.10), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            model.selectRemoteProfile(profile.id)
        }
    }

    @ViewBuilder
    private func connectionRemotePhoto(_ profile: RemoteDeviceProfile) -> some View {
        if let resource = RemoteCatalog.photoResource(for: profile.model) {
            RemoteCatalogPhoto(resourceName: resource).frame(width: 94, height: 184)
        } else {
            UnrecognizedRemotePhoto().frame(width: 94, height: 184)
        }
    }

}

private struct ConnectionActionChipButton: View {
    let title: String
    let systemImage: String
    let tint: Color
    let isEmphasized: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let activeHover = isHovered && !isDisabled
        let labelColor: Color = isEmphasized ? tint : .primary.opacity(activeHover ? 0.92 : 0.78)
        let fillColor: Color = isEmphasized
            ? tint.opacity(activeHover ? 0.16 : 0.09)
            : Color.primary.opacity(activeHover ? 0.08 : 0.045)
        let strokeColor: Color = isEmphasized
            ? tint.opacity(activeHover ? 0.42 : 0.24)
            : Color.secondary.opacity(activeHover ? 0.30 : 0.18)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .foregroundStyle(labelColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(
                fillColor,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(strokeColor, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.45 : 1)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

private struct ConnectionSubtleDestructiveButton: View {
    let title: String
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let activeHover = isHovered && !isDisabled
        Button(role: .destructive, action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
            }
            .foregroundStyle(activeHover ? Color.red : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                activeHover ? Color.red.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.45 : 1)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}
