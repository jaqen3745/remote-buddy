import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import RemoteBuddy

@Suite("Local structured diagnostics")
struct LocalDiagnosticTests {
    @Test func mainQueueDelayExcludesTheScheduledIntervalAndClampsEarlyDelivery() {
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let deadline = start + .milliseconds(50)
        #expect(DiagnosticTimeline.delayMilliseconds(deadline: deadline, now: start) == 0)
        #expect(DiagnosticTimeline.delayMilliseconds(deadline: deadline, now: deadline) == 0)
        #expect(DiagnosticTimeline.delayMilliseconds(deadline: deadline, now: start + .milliseconds(123)) == 73)
    }

    @Test func structuredEventsAreWrittenToTheLocalLog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("runtime.log")
        let logger = AppLogger(logURL: log, reportFailure: { _ in })
        let entry = "SETTINGS loaded category=remote_profiles count=1"
        logger.write(entry)
        logger.flush()
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text.contains(entry))
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(files == [".remotebuddy-diagnostic-log.lock", "runtime.log"])
    }

    @Test func diagnosticErrorsKeepStructuredContextWithoutCapturingDescriptions() {
        let error = NSError(domain: "Runtime", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "user supplied text",
            NSFilePathErrorKey: "/Users/probe/Remote Buddy/Driver.swift",
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 13),
        ])
        let detail = AppLogger.errorFields(error)
        #expect(detail.contains("error_domain=Runtime error_code=3"))
        #expect(detail.contains("underlying_domain=NSPOSIXErrorDomain underlying_code=13"))
        #expect(detail.contains("/Users/probe/Remote Buddy/Driver.swift"))
        #expect(!detail.contains("user supplied text"))
    }

    @Test func diagnosticErrorPathsRedactCurrentHomeDirectoryOnly() {
        #expect(AppLogger.redactedPath("/Users/alice/Library/Logs/RemoteBuddy/app.log", homeDirectoryPath: "/Users/alice") == "~/Library/Logs/RemoteBuddy/app.log")
        #expect(AppLogger.redactedPath("/Users/alice", homeDirectoryPath: "/Users/alice/") == "~")
        #expect(AppLogger.redactedPath("/Users/alice2/Library/Logs/app.log", homeDirectoryPath: "/Users/alice") == "/Users/alice2/Library/Logs/app.log")
        #expect(AppLogger.redactedPath("/Library/Audio/Plug-Ins/HAL", homeDirectoryPath: "/Users/alice") == "/Library/Audio/Plug-Ins/HAL")

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let error = NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [
            NSFilePathErrorKey: home + "/Library/Logs/RemoteBuddy/test.log",
        ])
        let detail = AppLogger.errorFields(error)
        #expect(detail.contains("path=~/Library/Logs/RemoteBuddy/test.log"))
        #expect(!detail.contains(home))
    }

    @Test func disabledLoggingDoesNotCreateAnEventFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("runtime.log")
        let logger = AppLogger(logURL: log, reportFailure: { _ in }, isEnabled: false)
        logger.write("SETTINGS loaded category=remote_profiles count=1")
        logger.flush()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(logger.appendingRecentLog(to: "Summary") == "Summary")
    }

    @Test func copiedDiagnosticsIncludeTheLatestThreeHundredRuntimeLinesAcrossRotation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(
            logURL: directory.appendingPathComponent("runtime.log"),
            maximumFileSize: 8 * 1_024,
            reportFailure: { _ in }
        )
        #expect(logger.appendingRecentLog(to: "Summary") == "Summary")

        logger.write("record=0")
        #expect(logger.appendingRecentLog(to: "Summary").contains("record=0\n"))

        for number in 1...305 {
            logger.write("record=\(number)")
        }

        let copied = logger.appendingRecentLog(to: "Summary")
        let asynchronous = await withCheckedContinuation { continuation in
            logger.assembleDiagnostics("Summary") { continuation.resume(returning: $0) }
        }
        #expect(asynchronous == copied)
        let expectedRecords = (6...305).map { "record=\($0)" }
        let copiedRecords = copied.split(separator: "\n").compactMap { line in
            line.split(separator: " ").last.map(String.init)
        }.filter { $0.hasPrefix("record=") }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.contains { $0.hasPrefix("runtime.part-") })
        #expect(copied.hasPrefix("Summary\n\n"))
        #expect(copiedRecords == expectedRecords)
    }
    @Test func copiedDiagnosticsIncludePreviousSessionAndSkipSymlinks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = directory.appendingPathComponent("remotebuddy.app-previous.log")
        let now = Date()
        let first = AppLogger(logURL: previous)
        first.writeSynchronously("device=example report=022102", at: now)
        let unrelated = directory.appendingPathComponent("unrelated.txt")
        try Data("Remote Buddy runtime log (UTF-8)\nnot a diagnostic record\n".utf8).write(to: unrelated)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("remotebuddy.app-symlink.log"), withDestinationURL: unrelated
        )
        let second = AppLogger(logURL: directory.appendingPathComponent("remotebuddy.app-current.log"))
        second.writeSynchronously("second process started", at: now.addingTimeInterval(1))
        let copied = second.appendingRecentLog(to: "Summary")
        let asynchronous = await withCheckedContinuation { continuation in
            second.assembleDiagnostics("Summary") { continuation.resume(returning: $0) }
        }
        #expect(asynchronous == copied)
        #expect(copied.contains("device=example report=022102"))
        #expect(copied.contains("second process started"))
        #expect(!copied.contains("not a diagnostic record"))
    }

    @Test func writesStayOnOwnedSessionDescriptorWhenThePathIsReplaced() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("runtime.log")
        let owned = directory.appendingPathComponent("owned.log")
        let unrelated = directory.appendingPathComponent("user-data")
        let logger = AppLogger(logURL: log, reportFailure: { _ in })
        try FileManager.default.moveItem(at: log, to: owned)
        try Data("untouched".utf8).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: unrelated)
        logger.writeSynchronously("owned session", at: Date())
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "untouched")
        #expect(try String(contentsOf: owned, encoding: .utf8).contains("owned session"))
    }

    @Test @MainActor func settingsDiagnosticSnapshotPreservesDetailsOnClipboard() async {
        let snapshot = SettingsDiagnosticSnapshot(
            appVersion: "1.2.3",
            appBuild: "42",
            macosVersion: "15.3.1",
            architecture: "arm64",
            isRosetta: false,
            bluetoothGranted: true,
            inputMonitoringGranted: true,
            accessibilityGranted: false,
            remoteConnected: true,
            remoteModel: "小米蓝牙遥控器 (xiaomi)",
            virtualMicrophoneReady: true,
            audioOutputReady: true,
            voiceTool: "wechat",
            voiceShortcutName: "Ctrl (⌃) + Shift (⇧) + R",
            runtimeLogAvailable: true,
            runtimeLogPath: "/tmp/test.log",
            runtimeLogSizeBytes: 2048,
            generatedAt: Date(timeIntervalSince1970: 1700000000)
        )

        let summary = snapshot.summary
        #expect(summary.contains("1.2.3 (Build 42)"))
        #expect(summary.contains("15.3.1 (arm64)"))
        #expect(summary.contains("蓝牙 / Bluetooth: 已授权 (Granted)"))
        #expect(summary.contains("辅助功能 / Accessibility: 未授权 (Denied)"))
        #expect(summary.contains("遥控器连接 / Remote Connected: 已连接 (Yes) [小米蓝牙遥控器 (xiaomi)]"))
        #expect(summary.contains("虚拟麦克风驱动 / Virtual Mic Driver: 已就绪 (Ready)"))
        #expect(summary.contains("语音工具 / Voice Tool: wechat"))
        #expect(summary.contains("语音快捷键 / Voice Shortcut: Ctrl (⌃) + Shift (⇧) + R"))
        #expect(summary.contains("日志文件状态 / Log Available: 存在"))
        #expect(!summary.contains("Privacy Notice"))
        #expect(!summary.contains("```yaml"))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let logger = AppLogger(logURL: url)
        let copied = await withCheckedContinuation { continuation in
            DiagnosticClipboard.copy(summary, logger: logger, board: board) {
                continuation.resume(returning: $0)
            }
        }
        #expect(copied)
        #expect(board.string(forType: .string)?.contains(summary) == true)
        #expect(snapshot.auditLog.contains("SETTINGS DIAGNOSTICS copied"))
        #expect(snapshot.auditLog.contains("bluetooth=true"))
        #expect(snapshot.auditLog.contains("accessibility=false"))
    }

    @Test func diagnosticSnapshotPreservesLogPathAndDeviceNames() {
        let logPath = "/Users/test-user/Library/Logs/RemoteBuddy/remotebuddy.log"
        let snapshot = SettingsDiagnosticSnapshot(
            appVersion: "1.0.0", bluetoothGranted: true, inputMonitoringGranted: true,
            accessibilityGranted: true, runtimeLogAvailable: true, runtimeLogPath: logPath
        )
        #expect(snapshot.runtimeLogPath == logPath)
        #expect(snapshot.summary.contains(logPath))
        #expect(AppLogger.deviceName("  Living Room Siri Remote  ") == "Living Room Siri Remote")
        #expect(AppLogger.deviceName(nil) == "unknown")
        #expect(BluetoothBridgeState.ready("Living Room Siri Remote").logDescription == "ready(Living Room Siri Remote)")
    }

    @Test func loggerCanBeToggledOffAndBackOnAtRuntime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("runtime.log")
        let logger = AppLogger(logURL: logURL, reportFailure: { _ in }, isEnabled: true)

        logger.write("first entry")
        logger.flush()
        #expect(try String(contentsOf: logURL, encoding: .utf8).contains("first entry"))

        logger.setEnabled(false)
        #expect(!logger.isEnabled)
        logger.write("suppressed entry")
        logger.flush()

        let textWhileDisabled = try String(contentsOf: logURL, encoding: .utf8)
        #expect(textWhileDisabled.contains("LOGS disabled_by_user"))
        #expect(!textWhileDisabled.contains("suppressed entry"))

        logger.setEnabled(true)
        #expect(logger.isEnabled)
        logger.write("resumed entry")
        logger.flush()

        let textAfterReenable = try String(contentsOf: logURL, encoding: .utf8)
        #expect(textAfterReenable.contains("LOGS enabled_by_user"))
        #expect(textAfterReenable.contains("resumed entry"))
        #expect(!textAfterReenable.contains("suppressed entry"))
    }

    @Test func loggerStartingDisabledCreatesFileOnlyAfterBeingEnabled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("deferred.log")
        let logger = AppLogger(logURL: logURL, reportFailure: { _ in }, isEnabled: false)

        logger.write("ignored before enable")
        logger.flush()
        #expect(!FileManager.default.fileExists(atPath: logURL.path))

        logger.setEnabled(true)
        logger.write("written after enable")
        logger.flush()

        let contents = try String(contentsOf: logURL, encoding: .utf8)
        #expect(contents.contains("LOGS enabled_by_user"))
        #expect(contents.contains("written after enable"))
        #expect(!contents.contains("ignored before enable"))
    }

    @Test @MainActor func diagnosticLoggingPreferenceDefaultsTrueAndPersists() throws {
        let defaults = EphemeralUserDefaults()

        #expect(AppLogger.shouldEnableSharedLogging(arguments: ["RemoteBuddy"], environment: [:], defaults: defaults))
        #expect(!AppLogger.shouldEnableSharedLogging(arguments: ["TestBundle.xctest"], environment: [:], defaults: defaults))

        let settings = AppSettings(defaults: defaults)
        #expect(settings.diagnosticLoggingEnabled)

        settings.diagnosticLoggingEnabled = false
        #expect(!AppLogger.shouldEnableSharedLogging(arguments: ["RemoteBuddy"], environment: [:], defaults: defaults))
        #expect(!AppSettings(defaults: defaults).diagnosticLoggingEnabled)

        settings.diagnosticLoggingEnabled = true
        #expect(AppLogger.shouldEnableSharedLogging(arguments: ["RemoteBuddy"], environment: [:], defaults: defaults))
        #expect(AppSettings(defaults: defaults).diagnosticLoggingEnabled)

        let snapshot = SettingsDiagnosticSnapshot(
            appVersion: "1.0.0",
            bluetoothGranted: true,
            inputMonitoringGranted: true,
            accessibilityGranted: true,
            runtimeLogEnabled: false,
            runtimeLogAvailable: false
        )
        #expect(snapshot.summary.contains("日志记录状态 / Logging Enabled: 已关闭 (Disabled)"))
        #expect(snapshot.summary.contains("日志文件状态 / Log Available: 未找到 (Not Found)"))

        let localization = LocalizationStore(settings: settings)
        for key in [
            "diagnostics.logs.enabled.title",
            "diagnostics.logs.enabled.detail",
            "diagnostics.logs.disabled_empty",
            "diagnostics.logs.disabled_empty.detail",
        ] {
            localization.select(.english)
            let english = localization.text(key)
            localization.select(.simplifiedChinese)
            let chinese = localization.text(key)
            #expect(english != key)
            #expect(chinese != key)
            #expect(english != chinese)
        }
    }

    @Test @MainActor func settingsDiagnosticCaptureIncludesTapModeAndFullConfiguration() throws {
        let defaults = EphemeralUserDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.applicationLanguage = .simplifiedChinese
        settings.onboardingCompletedVersion = AppSettings.currentOnboardingVersion
        settings.onboardingStep = .complete
        settings.setOnboardingVoiceTool(.typeless)
        settings.voiceKeyMode = .suggestedShortcut
        settings.voiceShortcutState = .secondary(.rightCommand)
        settings.voiceTapModeEnabled = true
        settings.bypassInputSourceSwitching = true
        settings.voiceAutoStopDuration = .fifteenMinutes
        settings.g9n9nBluetoothLogRecoveryEnabled = true
        settings.setAllApplicationIntegrations(enabled: false)
        settings.setApplicationIntegration(.weChat, enabled: true)
        settings.setApplicationIntegration(.chatGPT, enabled: true)
        settings.verifiedVoiceToolBinding = VoiceToolUserBinding(
            tool: .typeless,
            shortcut: .suggestedShortcut,
            gestureMode: .toggle,
            source: .documentedDefault,
            validationState: .verified
        )
        let profile = RemoteDeviceProfile(
            model: .chromecastVoiceRemote,
            customName: "Living Room",
            bluetoothIdentifier: UUID(uuidString: "DEEA022C-813B-5851-318E-37394085A944"),
            gainDB: 14.5,
            hidInputMode: .bluetoothLogRecovery,
            voiceButtonMode: .holdToTalk,
            mappings: AppSettings.defaultMappings(for: .chromecastVoiceRemote)
        )
        settings.remoteDeviceProfiles = [profile]
        settings.selectedRemoteProfileID = profile.id

        let model = BridgeAppModel(settings: settings, initialAudioDevices: [])
        model.voiceTapSession.setEnabled(true)
        model.isVoiceTriggerEnabled = true
        model.bluetoothLoggingProfileStatus = .installed
        model.voiceKeyCompatibilityWarning = .karabiner
        let localization = LocalizationStore(settings: settings)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(logURL: directory.appendingPathComponent("diag.log"), reportFailure: { _ in })

        let snapshot = SettingsDiagnosticSnapshot.capture(
            appVersion: "26.12.04",
            appBuild: "1109",
            bluetoothGranted: true,
            inputMonitoringGranted: true,
            accessibilityGranted: true,
            postEventAccessGranted: true,
            settings: settings,
            model: model,
            localization: localization,
            logger: logger,
            systemFunctionKeyUsage: .assigned
        )

        let summary = snapshot.summary
        #expect(summary.contains("**界面语言 / App Language:** zh-Hans (zh-Hans)"))
        #expect(summary.contains("**引导向导 / Onboarding:** 已完成 (Completed, v\(AppSettings.currentOnboardingVersion))"))
        #expect(summary.contains("系统 Fn 键占用 / System Fn Key Usage: assigned"))
        #expect(summary.contains("语音快捷键兼容提示 / Voice Shortcut Warning: karabiner"))
        #expect(summary.contains("已配置遥控器 / Saved Remotes: 1 (selected=\(profile.id.uuidString))"))
        #expect(summary.contains("hidInput=bluetooth_log_recovery"))
        #expect(summary.contains("voiceButton=hold_to_talk"))
        #expect(summary.contains("gain=14.5dB"))
        #expect(summary.contains("G9N9N 蓝牙日志恢复 / G9N9N BTLE Log Recovery: 已开启 (Enabled) (profile=installed)"))
        #expect(summary.contains("音频输出 / Audio Output:"))
        #expect(summary.contains("按键映射状态 / Button Mapping Status: button_mapping.status.disabled (matched_services=0, applied=false, voice_neutralized=false, power_suppressed=false, verification_failed=false)"))
        #expect(summary.contains("语音工具 / Voice Tool: typeless"))
        #expect(summary.contains("configured=shortcut:15:393216, temporary=right_command, trigger_active=true, status=voice_button.status.preparing"))
        #expect(summary.contains("点按模式 / Tap Mode: 已开启 (Enabled) (effective=true, session_enabled=true, cleanup_blocked=false, cleanup_pending=false)"))
        #expect(summary.contains("已验证工具绑定 / Verified Voice Binding: tool=typeless shortcut=shortcut:15:393216 gesture=toggle source=documented_default state=verified"))
        #expect(summary.contains("全局快捷键直通 / Bypass Input Source Switch: 已开启 (Enabled)"))
        #expect(summary.contains("自动停麦上限 / Voice Auto-Stop: 15 min"))
        #expect(summary.contains("已启用应用集成 / App Integrations: chatGPT, weChat"))
        #expect(summary.contains("配置健康状态 / Settings Health: corrupted=none, persistence_failed=none"))
        #expect(snapshot.auditLog.contains("voice_tool=typeless voice_key=shortcut:15:393216 tap_mode=true"))
    }

}

@Suite("Log directory selection")
struct LoggerDirectoryTests {
    @Test func missingLibraryDirectoryUsesPrivateHomeLocationWithoutIndexing() {
        let home = URL(fileURLWithPath: "/private/var/test-user", isDirectory: true)
        #expect(AppLogger.defaultLogDirectory(libraries: [], home: home).path == "/private/var/test-user/Library/Logs/RemoteBuddy")
        let library = URL(fileURLWithPath: "/some/Library", isDirectory: true)
        #expect(AppLogger.defaultLogDirectory(libraries: [library], home: home).path == "/some/Library/Logs/RemoteBuddy")
    }
}

@Suite("Diagnostic log retention")
struct DiagnosticLogRetentionTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func mappedNativeRepeatSurvivesThirtySecondsAndEndsOnRelease() throws {
        var now: TimeInterval = 0
        let filter = KeyboardEventSuppressor(uptime: { now })
        filter.arm(nativeEvents: [.keyboard(keyCode: 38)], edge: .down)
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 38, keyDown: true))
        #expect(filter.handle(type: .keyDown, event: event))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        for time: TimeInterval in [10, 20, 31, 45, 65] {
            now = time
            #expect(filter.handle(type: .keyDown, event: event))
        }
        filter.arm(nativeEvents: [.keyboard(keyCode: 38)], edge: .up)
        #expect(filter.handle(type: .keyUp, event: event))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        #expect(!filter.handle(type: .keyDown, event: event))
    }

    @Test func nativeFilterLogsOnlyMatchedEventsOutsideSecureInput() throws {
        var secureInput = false
        var logs: [String] = []
        let filter = KeyboardEventSuppressor(uptime: { 0 }, secureInputEnabled: { secureInput },
            logger: { logs.append($0) })
        let unrelated = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 13, keyDown: false))
        let mapped = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 38, keyDown: true))

        filter.arm(nativeEvents: [.keyboard(keyCode: 38)], edge: .down)
        logs.removeAll()
        #expect(!filter.handle(type: .keyUp, event: unrelated))
        #expect(logs.isEmpty)
        #expect(filter.handle(type: .keyDown, event: mapped))
        #expect(logs.count == 1)

        secureInput = true
        logs.removeAll()
        filter.arm(nativeEvents: [.keyboard(keyCode: 38)], edge: .up)
        #expect(filter.handle(type: .keyUp, event: mapped))
        #expect(logs.isEmpty)
    }

    @Test func logAndExportPreserveDeviceAndProtocolEvidence() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        let logger = AppLogger(logURL: url)
        let fields = "path=/Users/test-person/Driver.swift:42 result=failed " +
            "uuid=25E4280C-AC8F-493B-A10E-BCF02C7B6BC1 address=01:23:45:67:89:AB report=022102"
        logger.writeSynchronously(fields, at: Date())
        let written = try String(contentsOf: url, encoding: .utf8)
        let exported = logger.appendingRecentLog(to: "summary")
        #expect(written.contains(fields))
        #expect(exported.contains(fields))
    }

    @Test func oversizedRecordsReportOnceAndDoNotDisableLaterLogging() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var failures: [String] = []
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        let logger = AppLogger(logURL: url, maximumFileSize: 512,
                               reportFailure: { failures.append($0) })
        for _ in 0..<20 { logger.writeSynchronously(String(repeating: "x", count: 600), at: Date()) }
        #expect(failures == ["log_record_too_large"])
        logger.writeSynchronously("logging continues", at: Date())
        #expect(try String(contentsOf: url, encoding: .utf8).contains("logging continues"))
        #expect(try Data(contentsOf: url).count <= 512)
    }

    @Test func recordMustFitAlongsideHeaderAndLaterWritesStillWork() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var failures: [String] = []
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        let logger = AppLogger(logURL: url, maximumFileSize: 512,
                               reportFailure: { failures.append($0) })
        let date = Date(timeIntervalSince1970: 0)
        logger.writeSynchronously("x", at: date)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let headerBytes = lines[0].utf8.count + 1
        let recordPrefixBytes = lines[1].utf8.count // Remove x, add newline: same count.
        // This record fits by itself, but would exceed the file cap together with its header.
        logger.writeSynchronously(String(repeating: "z", count: 513 - headerBytes - recordPrefixBytes), at: date)
        #expect(failures == ["log_record_too_large"])
        logger.writeSynchronously("still available", at: date)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("still available"))
        #expect(!text.contains("zzz"))
        #expect(text.utf8.count <= 512)
    }

    @Test func sizeLimitRotatesAndRetainsBoundedPrivateLogsDuringSession() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        let logger = AppLogger(logURL: url, maximumFileSize: 512, archiveCount: 2)
        for index in 0..<30 {
            logger.writeSynchronously("message-\(index) " + String(repeating: "x", count: 100), at: Date())
        }
        let logs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "log" }
        #expect(logs.count == 3)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("message-29"))
        for file in logs {
            #expect(try Data(contentsOf: file).count <= 512)
            #expect(try String(contentsOf: file, encoding: .utf8).hasPrefix("Remote Buddy runtime log (UTF-8)\n"))
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
        }
    }

    @Test func textLogNeedsNoKeyAndPreservesUnicodeWithoutInjectedLines() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        let logger = AppLogger(logURL: url)
        logger.write("设备连接正常\nnew line")
        logger.flush()
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("设备连接正常 new line"))
        #expect(text.contains("seq=0"))
        #expect(text.split(separator: "\n").count == 2)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
    }

    @Test func initialLogSymlinkNeverOverwritesTarget() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("user-data")
        try Data("untouched".utf8).write(to: target)
        let url = root.appendingPathComponent("remotebuddy.app-test.log")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let logger = AppLogger(logURL: url)
        logger.writeSynchronously("must not overwrite", at: Date())
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
    }

    @Test func retentionKeepsNewestArchivesAndUnrelatedFiles() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("remotebuddy.app-old.log")
        let recent = root.appendingPathComponent("remotebuddy.app-recent.log")
        let unrelated = root.appendingPathComponent("sayall.app-old.log")
        for url in [old, recent, unrelated] { try Data("archive".utf8).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: recent.path)
        let logger = AppLogger(logURL: root.appendingPathComponent("remotebuddy.app-current.log"),
                               archiveCount: 1)
        withExtendedLifetime(logger) {
            #expect(!FileManager.default.fileExists(atPath: old.path))
            #expect(FileManager.default.fileExists(atPath: recent.path))
            #expect(FileManager.default.fileExists(atPath: unrelated.path))
        }
    }

    @Test func retentionSkipsActiveSessionsAndSymbolicLinks() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let activeURL = root.appendingPathComponent("remotebuddy.app-active.log")
        let active = AppLogger(logURL: activeURL)
        let target = root.appendingPathComponent("user-data")
        try Data("untouched".utf8).write(to: target)
        let link = root.appendingPathComponent("remotebuddy.app-link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let next = AppLogger(logURL: root.appendingPathComponent("remotebuddy.app-next.log"),
                             archiveCount: 0)
        let targetContents = try String(contentsOf: target, encoding: .utf8)
        let linkDestination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        withExtendedLifetime((active, next)) {
            active.writeSynchronously("still active", at: Date())
            #expect(FileManager.default.fileExists(atPath: activeURL.path))
            #expect(targetContents == "untouched")
            #expect(linkDestination == target.path)
        }
    }
}
