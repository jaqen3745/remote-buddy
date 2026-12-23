import Foundation
import Testing
@testable import RemoteBuddy

@Suite("ATVV protocol experiment")
@MainActor
struct ATVVExperimentTests {
    let hostStart = Data([0x04, 0, 2, 0])
    let open = Data([0x0C, 0])
    let startSearch = Data([0x08])
    let frame = Data(repeating: 0x11, count: 120)

    /// Warm mic in standby on a 0x011B remote, host stream running, stall watchdog off.
    private func armed(_ experiment: ATVVExperiment) throws -> (
        BridgeAppModel, BluetoothRemoteBridge, ControlledTestScheduler,
        () async -> Void, () -> [Data], () -> [Bool]
    ) {
        let (model, bridge, clock, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        bridge.deviceInformation.hidVersion = 0x011B
        bridge.atvvExperiment = experiment
        bridge.audioStallTimeout = nil
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        bridge.handleControl(hostStart)
        return (model, bridge, clock, flush, commands, keys)
    }

    @Test func eachVariantOffersOneModelOrNothing() {
        #expect(ATVVExperiment.control.capabilitiesRequest == Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03]))
        #expect(ATVVExperiment.captureOpen.capabilitiesRequest == ATVVExperiment.control.capabilitiesRequest)
        #expect(ATVVExperiment.onRequest.capabilitiesRequest == Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x00]))
        #expect(ATVVExperiment.pressToTalk.capabilitiesRequest == Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x01]))
        #expect(ATVVExperiment.withoutCapabilities.capabilitiesRequest == nil)
    }

    @Test func choiceIsStoredPerRemoteAndDefaultsToControl() {
        let defaults = EphemeralUserDefaults()
        let remote = UUID()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.atvvExperiment(forBluetoothIdentifier: remote) == .control)
        settings.setATVVExperiment(.pressToTalk, forBluetoothIdentifier: remote)
        #expect(AppSettings(defaults: defaults).atvvExperiment(forBluetoothIdentifier: remote) == .pressToTalk)
        #expect(settings.atvvExperiment(forBluetoothIdentifier: UUID()) == .control)
    }

    @Test func capabilitiesRetryRepeatsTheSameOffer() throws {
        let (_, bridge, _, _, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.atvvExperiment = .onRequest
        bridge.simulateAwaitingCapabilitiesForTesting(candidateFamily: .googleATVV)
        let token = try #require(bridge.capabilitiesRetryToken)
        let generation = try #require(bridge.currentGeneration())
        bridge.performCapabilitiesRetry(generation: generation, token: token)
        #expect(commands() == [Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x00])])
    }

    @Test func onRequestPressTogglesInputAndTheStreamKeepsRunning() async throws {
        let (model, bridge, clock, flush, commands, keys) = try armed(.onRequest)
        defer { bridge.stop() }
        bridge.handleControl(startSearch)
        await flush()
        #expect(model.voiceSession.isActive && keys() == [true])
        clock.advance(to: 4_000)
        bridge.handleAudio(frame)
        await flush()
        #expect(model.voiceSession.bluetoothVoiceDecodedSampleCount > 0)
        bridge.handleControl(startSearch)
        await flush()
        #expect(!model.voiceSession.isActive && model.warmMic != nil && bridge.streaming)
        #expect(commands() == [open])
    }

    @Test func controlStillIgnoresStartSearchWhileWarm() async throws {
        let (model, bridge, _, flush, commands, keys) = try armed(.control)
        defer { bridge.stop() }
        bridge.handleControl(startSearch)
        await flush()
        #expect(!model.voiceSession.isActive && keys().isEmpty && commands() == [open])
    }

    @Test(arguments: [true, false])
    func onePressReportedTwiceTogglesOnce(searchFirst: Bool) async throws {
        let (model, bridge, clock, flush, _, _) = try armed(.onRequest)
        defer { bridge.stop() }
        let audioStart = Data([0x04, 3, 2, 7])
        bridge.handleControl(searchFirst ? startSearch : audioStart)
        clock.advance(to: 1_050)
        bridge.handleControl(searchFirst ? audioStart : startSearch)
        await flush()
        #expect(model.voiceSession.isActive)
    }

    @Test func pressToTalkAdoptsTheNewStreamAndClosesItByItsID() async throws {
        let (model, bridge, clock, flush, commands, _) = try armed(.pressToTalk)
        defer { bridge.stop() }
        bridge.handleControl(Data([0, 4]))
        bridge.handleControl(Data([0x04, 1, 2, 5]))
        await flush()
        #expect(model.voiceSession.isActive)
        clock.advance(to: 3_000)
        #expect(commands() == [open]) // 00 04 announced the stream: nothing to reopen
        bridge.handleControl(Data([0, 4]))
        bridge.handleControl(Data([0x04, 1, 2, 6]))
        await flush()
        #expect(!model.voiceSession.isActive && model.warmMic != nil && bridge.streaming)
        clock.advance(to: 53_000) // idle rotation, 50 s after that stream started
        #expect(commands() == [open, Data([0x0D, 6])])
    }

    @Test func anAnnouncedStreamThatNeverStartsIsReopened() throws {
        let (model, bridge, clock, _, commands, _) = try armed(.pressToTalk)
        defer { bridge.stop() }
        bridge.handleControl(Data([0, 4]))
        clock.advance(to: 1_999)
        #expect(commands() == [open])
        clock.advance(to: 2_120)
        #expect(commands() == [open, open])
        #expect(model.warmMic != nil)
    }

    @Test func pressToTalkStartDuringReopenReplacesTheReopen() async throws {
        let (model, bridge, clock, flush, commands, _) = try armed(.pressToTalk)
        defer { bridge.stop() }
        bridge.handleControl(Data([0, 2]))
        bridge.handleControl(Data([0x04, 1, 2, 5]))
        await flush()
        #expect(model.voiceSession.isActive && bridge.streaming)
        clock.advance(to: 3_000)
        #expect(commands() == [open])
    }

    @Test func openRefusedDuringAButtonStreamKeepsTheLease() throws {
        let (model, bridge, _, _, _, _) = try armed(.pressToTalk)
        defer { bridge.stop() }
        bridge.handleControl(Data([0x0C, 0x0F, 0x80]))
        #expect(model.warmMic != nil && bridge.streaming && bridge.lifecycle.isReady)
    }

    @Test func experimentPressesDoNothingWhileTheWarmMicIsOff() throws {
        let (model, bridge, _, _, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.atvvExperiment = .onRequest
        bridge.handleControl(startSearch)
        #expect(commands().isEmpty)
        bridge.atvvExperiment = .pressToTalk
        bridge.handleControl(Data([0x04, 1, 2, 9]))
        #expect(commands() == [Data([0x0D, 9])])
        #expect(!bridge.streaming && keys().isEmpty && !model.voiceSession.isActive)
    }

    @Test func captureVariantOpensInCaptureModeAndItsAnswerIsNotAPress() async throws {
        let (model, bridge, _, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        bridge.atvvExperiment = .captureOpen
        let id = try #require(model.settings.selectedRemoteProfileID)
        #expect(model.startWarmMic(for: id))
        #expect(commands() == [Data([0x0C, 1])])
        bridge.handleControl(Data([0x04, 3, 2, 1])) // some firmware answers 0C 01 with reason 03
        await flush()
        #expect(bridge.streaming && !model.voiceSession.isActive && keys().isEmpty)
    }

    @Test func listenOnlyVariantNeverWritesOrDecodes() async throws {
        let (model, bridge, _, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.atvvExperiment = .withoutCapabilities
        bridge.handleControl(startSearch)
        bridge.handleControl(Data([0x04, 3, 2, 1]))
        bridge.handleAudio(frame)
        await flush()
        #expect(commands().isEmpty && keys().isEmpty)
        #expect(!bridge.streaming && !model.voiceSession.isActive)
    }

    @Test func summaryReportsDurationAudioAndGap() async throws {
        let (model, bridge, clock, flush, _, _) = try armed(.onRequest)
        defer { bridge.stop() }
        var lines: [String] = []
        model.warmMic?.log = { lines.append($0) }
        bridge.handleControl(startSearch)
        clock.advance(to: 1_100)
        bridge.handleAudio(frame)
        await flush()
        clock.advance(to: 2_000)
        bridge.handleControl(startSearch)
        #expect(lines.contains("REM MIC first_packet_ms=100"))
        #expect(lines.contains(
            "REM MIC input_summary variant=on_request actual_model=0x03 duration_ms=1000 " +
                "audio_ms=15 max_gap_ms=900 remote_stops=0 end=toggle"
        ))
    }
}
