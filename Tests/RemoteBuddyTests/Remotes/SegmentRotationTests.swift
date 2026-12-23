import Foundation
import Testing
@testable import RemoteBuddy

@Suite("HID 0x011B segment rotation")
@MainActor
struct SegmentRotationTests {
    let hostStart = Data([0x04, 0, 2, 0])
    let hostStop = Data([0, 0])
    let open = Data([0x0C, 0])
    let close = Data([0x0D, 0])
    let frame = Data(repeating: 0x11, count: 120)

    /// Long recording that has streamed for 50 s with the stall watchdog armed.
    private func rotatingRecording() async throws -> (
        BridgeAppModel, BluetoothRemoteBridge, ControlledTestScheduler,
        () async -> Void, () -> [Data], () -> [Bool]
    ) {
        let (model, bridge, clock, flush, _, commands, keys) = try makeChromecastSmartToggleFixture()
        bridge.deviceInformation.hidVersion = 0x011B
        #expect(model.toggleLongRecording())
        bridge.handleControl(hostStart)
        for second in 2...50 {
            clock.advance(to: UInt64(second) * 1_000)
            bridge.handleAudio(frame)
            await flush()
        }
        clock.advance(to: 51_000)
        let control = { commands().filter { $0.first != 0x0E } }
        #expect(control() == [open, close, open])
        return (model, bridge, clock, flush, control, keys)
    }

    @Test(arguments: [true, false])
    func rotationKeepsTheSessionWhicheverReplyArrivesFirst(stopFirst: Bool) async throws {
        let (model, bridge, clock, flush, control, keys) = try await rotatingRecording()
        defer { bridge.stop() }
        bridge.handleControl(stopFirst ? hostStop : hostStart)
        clock.advance(to: 52_400)
        bridge.handleControl(stopFirst ? hostStart : hostStop)
        let before = model.voiceSession.bluetoothVoiceDecodedSampleCount
        bridge.handleAudio(frame)
        await flush()
        #expect(model.longRecordingRequested && model.voiceSession.isActive && bridge.streaming)
        #expect(model.voiceSession.bluetoothVoiceDecodedSampleCount > before)
        #expect(keys() == [true])
        bridge.audioStallTimeout = nil
        bridge.scheduleAudioStallWatchdog()
        clock.advance(to: 102_400)
        #expect(control() == [open, close, open, close, open])
    }

    @Test func stoppingDuringRotationClosesTheLateStream() async throws {
        let (model, bridge, clock, flush, control, keys) = try await rotatingRecording()
        defer { bridge.stop() }
        #expect(model.toggleLongRecording())
        bridge.handleControl(hostStop)
        await flush()
        clock.advance(to: 52_000)
        bridge.handleControl(hostStart)
        await flush()
        #expect(!model.longRecordingRequested && !model.voiceSession.isActive && !bridge.streaming)
        #expect(control().last == close)
        #expect(keys().first == true)
    }

    @Test func unansweredReopenEndsTheRecording() async throws {
        let (model, bridge, clock, flush, _, _) = try await rotatingRecording()
        defer { bridge.stop() }
        bridge.handleControl(hostStop)
        clock.advance(to: 55_999)
        #expect(bridge.streaming)
        clock.advance(to: 56_000)
        await flush()
        #expect(!bridge.streaming && !model.longRecordingRequested)
    }

    @Test func otherHardwareIsNotRotated() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.audioStallTimeout = nil
        #expect(model.toggleLongRecording())
        bridge.handleControl(hostStart)
        await flush()
        clock.advance(to: 55_000)
        #expect(commands().filter { $0.first != 0x0E } == [open])
    }

    @Test func keyThatFollowsItsOwnAudioStopDoesNotRestartRecording() async throws {
        let (model, bridge, clock, flush, _, commands, _) = try makeChromecastSmartToggleFixture()
        defer { bridge.stop() }
        bridge.deviceInformation.hidVersion = 0x011B
        #expect(model.toggleLongRecording())
        bridge.handleControl(hostStart)
        await flush()
        bridge.handleControl(Data([0, 2]))
        await flush()
        clock.advance(to: 1_200)
        #expect(model.toggleLongRecording())
        #expect(!model.longRecordingRequested)
        #expect(commands().filter { $0 == open }.count == 1)
    }
}
