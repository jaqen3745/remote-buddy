import Foundation
import Testing
@testable import RemoteBuddy

@Suite("REM warm microphone")
@MainActor
struct WarmMicrophoneTests {
    let hostStart = Data([0x04, 0, 2, 0])
    let open = Data([0x0C, 0])
    let close = Data([0x0D, 0])
    let frame = Data(repeating: 0x11, count: 120)

    @Test func requiresExplicitActivationAndSupportedRemote() throws {
        let (model, bridge, _, _, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.warmMic == nil)
        #expect(!model.startWarmMic(for: id))
        bridge.deviceInformation.hidVersion = 0x011B
        #expect(!model.startWarmMic(for: UUID()))
        model.settings.showStatusBarIcon = false
        #expect(!model.startWarmMic(for: id))
        model.settings.showStatusBarIcon = true
        #expect(commands().isEmpty)
        #expect(model.startWarmMic(for: id))
        #expect(!model.startWarmMic(for: id))
        #expect(commands() == [open])
    }

    @Test func standbyDropsQueuedAudioAndMixedFramesAcrossTheInputBoundary() async throws {
        let (model, bridge, _, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        bridge.handleAudio(frame)
        bridge.handleAudio(frame.prefix(60))
        #expect(!model.shouldKeepVirtualAudioActive)
        #expect(!model.isStreaming && keys().isEmpty)
        #expect(model.toggleLongRecording())
        bridge.handleAudio(frame.prefix(60))
        await flush()
        #expect(model.voiceSession.bluetoothVoiceDecodedSampleCount == 0)
        bridge.handleAudio(frame)
        await flush()
        #expect(model.voiceSession.bluetoothVoiceDecodedSampleCount == 240)
        #expect(keys() == [true])
        #expect(model.toggleLongRecording())
        bridge.handleAudio(frame)
        await flush()
        #expect(model.voiceSession.bluetoothVoiceDecodedSampleCount == 240)
        #expect(!model.voiceSession.isActive)
        #expect(bridge.streaming)
        #expect(commands() == [open])
        model.warmMic?.stop(reason: "test")
        #expect(!bridge.streaming && model.warmMic == nil)
        #expect(commands().last == close)
    }

    @Test func physicalPressTogglesOnceAndReopenDoesNotPressAgain() async throws {
        let (model, bridge, clock, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        await flush()
        #expect(keys().isEmpty)
        let press = Data([0x04, 3, 2, 7])
        bridge.handleControl(press)
        bridge.handleControl(press)
        await flush()
        #expect(keys() == [true])
        #expect(!model.smartToggle.isActive)
        bridge.handleControl(Data([0, 2]))
        clock.advance(to: 1_120)
        #expect(commands() == [open, open])
        bridge.handleControl(hostStart)
        await flush()
        #expect(keys() == [true])
        bridge.handleControl(Data([0x04, 3, 2, 8]))
        await flush()
        #expect(!model.voiceSession.isActive)
        #expect(model.warmMic != nil)
        #expect(keys() == [true, false])
    }

    @Test func stopBeforeAnOrdinaryKeyKeepsTheLease() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        #expect(model.toggleLongRecording())
        await flush()
        bridge.handleControl(Data([0, 2]))
        #expect(model.toggleLongRecording())
        await flush()
        clock.advance(to: 1_120)
        #expect(model.warmMic != nil && !model.voiceSession.isActive)
        #expect(!model.longRecordingRequested)
        #expect(commands() == [open, open])
    }

    @Test func stallAndLongInputReopenInsteadOfEnding() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        #expect(model.toggleLongRecording())
        await flush()
        clock.advance(to: 3_000) // stall watchdog
        clock.advance(to: 3_250)
        #expect(commands() == [open, close]) // waits for the real close ack
        bridge.handleControl(Data([0, 0]))
        clock.advance(to: 3_370)
        #expect(model.warmMic != nil && model.voiceSession.isActive)
        #expect(commands() == [open, close, open])
        bridge.audioStallTimeout = nil
        bridge.handleControl(hostStart)
        clock.advance(to: 58_369)
        #expect(commands() == [open, close, open])
        clock.advance(to: 58_370) // 55 s after the replacement stream started
        #expect(commands() == [open, close, open, close])
        #expect(model.warmMic != nil && model.voiceSession.isActive)
    }

    @Test func unacknowledgedStallCloseStillReopens() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        clock.advance(to: 3_000)
        clock.advance(to: 8_000) // stream stop watchdog
        await flush()
        clock.advance(to: 8_120)
        #expect(model.warmMic != nil)
        #expect(commands() == [open, close, open])
    }

    @Test(arguments: [true, false])
    func buttonStopWhileClosingWaitsForTheCloseAck(acknowledged: Bool) async throws {
        let (model, bridge, clock, _, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        clock.advance(to: 3_000) // stall close
        clock.advance(to: 3_030)
        bridge.handleControl(Data([0, 2]))
        clock.advance(to: 3_250)
        #expect(commands() == [open, close])
        if acknowledged { bridge.handleControl(Data([0, 0])) }
        clock.advance(to: acknowledged ? 3_370 : 3_650)
        #expect(commands() == [open, close, open])
        #expect(model.warmMic != nil)
    }

    @Test func repeatedStopsWithoutAudioEndTheLease() async throws {
        let (model, bridge, clock, _, _, _, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        for attempt in 1...6 {
            bridge.handleControl(hostStart)
            bridge.handleControl(Data([0, 2]))
            clock.advance(to: UInt64(1_000 + attempt * 120))
            #expect((model.warmMic != nil) == (attempt <= 5))
        }
    }

    @Test func logsStartLatencyReopenGapAndSilentTail() async throws {
        let (model, bridge, clock, flush, _, _, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        var lines: [String] = []
        model.warmMic?.log = { lines.append($0) }
        bridge.handleControl(hostStart)
        #expect(model.toggleLongRecording())
        clock.advance(to: 1_200)
        bridge.handleAudio(frame)
        await flush()
        #expect(lines.contains("REM MIC first_audio_ms=200 after_stop=false started_during_reopen=false"))
        bridge.handleControl(Data([0, 2]))
        clock.advance(to: 1_320)
        bridge.handleControl(hostStart)
        clock.advance(to: 2_600)
        bridge.handleAudio(frame)
        await flush()
        #expect(lines.contains("REM MIC reopen_gap_ms=1400"))
        clock.advance(to: 3_000)
        #expect(model.toggleLongRecording())
        #expect(lines.contains("REM MIC input_end_silent_ms=400 had_audio=true after_stop=false"))
    }

    @Test func idleRotationDoesNotExtendThirtyMinuteLease() async throws {
        let (model, bridge, clock, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        bridge.audioStallTimeout = nil
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        for cycle in 0..<35 {
            let deadline = UInt64(51_000 + cycle * 50_120)
            clock.advance(to: deadline)
            #expect(commands().last == close)
            bridge.handleControl(Data([0, 0]))
            clock.advance(to: deadline + 120)
            #expect(commands().last == open)
            bridge.handleControl(hostStart)
        }
        clock.advance(to: 1_800_999)
        #expect(model.warmMic != nil)
        clock.advance(to: 1_801_000)
        await flush()
        #expect(model.warmMic == nil && !bridge.streaming)
        #expect(keys().isEmpty)
        #expect(commands().last == close)
        #expect(clock.activeCount == 0)
    }

    @Test func useRenewsLeaseAndNeverRotatesMidSpeech() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        bridge.audioStallTimeout = nil
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        let firstExpiry = try #require(clock.tasks.first { $0.delay == 1_800_000 })
        clock.advance(to: 50_500)
        #expect(model.toggleLongRecording())
        await flush()
        firstExpiry.fire(includingCancelled: true)
        clock.advance(to: 52_000)
        #expect(model.warmMic != nil && commands() == [open])
        #expect(model.toggleLongRecording())
        clock.advance(to: 52_001)
        #expect(commands().last == close)
        #expect(clock.tasks.contains { $0.due == 1_850_500 && $0.action != nil })
    }

    @Test(arguments: ["reset", "sleep", "disconnect", "timeout", "quit"])
    func cancellationRejectsLateHostResponsesAndImplicitAudio(reason: String) async throws {
        let (model, bridge, clock, flush, _, _, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        switch reason {
        case "reset": model.resetVoiceState()
        case "sleep": bridge.setSystemSuspended(true, reason: "sleep")
        case "disconnect": bridge.resetSession(reason: .disconnected)
        case "quit": model.prepareForTermination()
        default: clock.advance(to: 6_001)
        }
        clock.advance(to: 12_000)
        bridge.handleControl(hostStart)
        bridge.handleAudio(frame)
        await flush()
        #expect(model.warmMic == nil && !bridge.streaming && !model.isStreaming)
        #expect(keys().isEmpty)
    }
}
