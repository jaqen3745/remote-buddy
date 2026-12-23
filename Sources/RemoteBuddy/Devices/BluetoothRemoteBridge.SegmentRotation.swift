import Foundation

/// HID 0x011B firmware silently stops a host-opened stream about 60 s after `MIC_OPEN` and
/// ignores `MIC_EXTEND`. Replace the transport stream before that with `MIC_CLOSE` + `MIC_OPEN`
/// while the voice session, the voice key and the audio route stay as they are.
/// Audio is lost for a little over a second at each boundary.
extension BluetoothRemoteBridge {
    static let segmentDuration: TimeInterval = 50
    static let segmentReopenTimeout: TimeInterval = 5

    /// The old stream's `AUDIO_STOP` and the new one's `AUDIO_START` may arrive in either order.
    struct SegmentRotation: Equatable {
        var awaitingStop = true
        var awaitingStart = true
    }

    func scheduleSegmentRotation() {
        segmentRotationTimer?.cancel()
        segmentRotationTimer = nil
        guard deviceInformation.hidVersion == 0x011B, hostOpenedStream, streaming,
              let generation = currentGeneration() else { return }
        segmentRotationTimer = scheduleMicrophoneClose(Self.segmentDuration) { [weak self] in
            guard let self, self.currentGeneration() == generation else { return }
            self.rotateSegment()
        }
    }

    private func rotateSegment() {
        guard streaming, hostOpenedStream, microphoneOpened, !microphoneClosePending,
              streamStopWatchdog == nil, !systemSuspension.isSuspended else { return }
        let capture = prefersCaptureModeMicrophoneOpen
        // Do not wait for AUDIO_STOP: waiting more than a second makes the gap longer.
        guard submitControlWrite(ATVVProtocol.microphoneClose(
                  version: capabilities.version,
                  sessionID: ATVVProtocol.hostOpenedStreamID
              )).isAccepted,
              submitControlWrite(ATVVProtocol.microphoneOpen(
                  version: capabilities.version,
                  codec: capabilities.selectedCodec,
                  mode: capture ? .capture : .playback
              )).isAccepted
        else {
            AppLogger.shared.write("ATVV SEGMENT rotate_write_failed")
            return
        }
        segmentRotation = SegmentRotation()
        hostMicrophoneOpenSentAt = nowUptime()
        hostMicrophoneOpenUsedCaptureMode = capture
        scheduleAudioStallWatchdog()
        AppLogger.shared.write("ATVV SEGMENT rotating session=\(sessionID)")
    }

    /// Returns true when this `AUDIO_STOP` belongs to the segment being replaced.
    func consumeSegmentStop(reasonByte: UInt8?) -> Bool {
        guard reasonByte == 0x00, segmentRotation?.awaitingStop == true else { return false }
        segmentRotation?.awaitingStop = false
        finishSegmentRotationIfComplete()
        return true
    }

    /// Returns true when this `AUDIO_START` opens the replacement segment.
    func consumeSegmentStart(sessionID newSessionID: UInt8, explicitSessionID: UInt8?,
                             capabilities newCapabilities: ATVVCapabilities) -> Bool {
        guard segmentRotation?.awaitingStart == true else { return false }
        capabilities = newCapabilities
        sessionID = newSessionID
        if let explicitSessionID { activeStreamSessionID = explicitSessionID }
        audioDecoder.restartCodec()
        // Arm while still awaiting: audio can lag this notification. The first packet re-arms.
        scheduleAudioStallWatchdog()
        segmentRotation?.awaitingStart = false
        finishSegmentRotationIfComplete()
        scheduleSegmentRotation()
        AppLogger.shared.write("ATVV SEGMENT resumed session=\(newSessionID)")
        return true
    }

    private func finishSegmentRotationIfComplete() {
        if segmentRotation?.awaitingStop == false, segmentRotation?.awaitingStart == false {
            segmentRotation = nil
        }
    }

    /// Returns true when a replacement `MIC_OPEN` is still unanswered, so the caller must
    /// make sure the late stream does not start a new session.
    @discardableResult
    func cancelSegmentRotation() -> Bool {
        let openInFlight = segmentRotation?.awaitingStart == true
        segmentRotationTimer?.cancel()
        segmentRotationTimer = nil
        segmentRotation = nil
        return openInFlight
    }
}
