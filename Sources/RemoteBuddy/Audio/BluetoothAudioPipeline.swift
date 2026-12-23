import Foundation

/// Decoder mutation belongs exclusively to queue. The lock protects admission,
/// connection generation and diagnostic snapshots; it never spans decoding or a
/// callback. Normal stop preserves preceding audio and event order; reset cancels
/// all work from the old connection. No CoreBluetooth or settings objects cross.
final class BluetoothAudioPipeline: @unchecked Sendable {
    typealias Delivery = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    private let queue: DispatchQueue
    private let deliver: Delivery
    private let decoder = ATVVAudioDecoder()
    private let lock = NSLock()
    private let maximumPendingBytes: Int
    private var generation: UInt64 = 0
    private var active = false
    private var pendingBytes = 0
    private var pendingStreamEvents = 0
    private var fragmentBytes = 0
    // Only accessed on the decoder queue. Never deliver a frame containing standby bytes.
    private var mutedFragment = false

    init(queue: DispatchQueue = DispatchQueue(label: "RemoteBuddy.bluetoothAudio", qos: .userInitiated),
         maximumPendingBytes: Int = 16_000,
         deliver: @escaping Delivery = { action in DispatchQueue.main.async { action() } }) {
        self.queue = queue
        self.maximumPendingBytes = maximumPendingBytes
        self.deliver = deliver
    }

    var isStreaming: Bool { lock.withLock { active } }
    var hasPendingVoiceWork: Bool {
        lock.withLock { active || pendingBytes > 0 || pendingStreamEvents > 0 }
    }
    var pendingByteCount: Int { lock.withLock { fragmentBytes } }
    private func isCurrent(_ token: UInt64) -> Bool { lock.withLock { generation == token } }

    @discardableResult
    func beginStream(onStart: @escaping @MainActor @Sendable () -> Void) -> Bool {
        lock.lock()
        guard !active else { lock.unlock(); return false }
        active = true
        pendingStreamEvents += 1
        let token = generation
        lock.unlock()
        queue.async { [self] in
            guard isCurrent(token) else { return }
            decoder.beginStream()
            mutedFragment = false
            deliver { [self] in
                guard finishStreamEvent(token) else { return }
                onStart()
            }
        }
        return true
    }

    /// The remote started a new stream inside the same voice session.
    func restartCodec() {
        let token: UInt64? = lock.withLock { active ? generation : nil }
        guard let token else { return }
        queue.async { [self] in
            guard isCurrent(token) else { return }
            decoder.reset()
            _ = decoder.beginStream()
            mutedFragment = false
            lock.withLock { if generation == token { fragmentBytes = 0 } }
        }
    }

    func endStream(
        frameSize: Int = 120,
        sampleRate: Double = 16_000,
        frameFormat: ATVVFrameFormat? = nil,
        gainDB: Double = 10,
        onDecoded: (@MainActor @Sendable ([Int16]) -> Void)? = nil,
        onStop: @escaping @MainActor @Sendable () -> Void
    ) {
        lock.lock()
        guard active else { lock.unlock(); return }
        active = false
        pendingStreamEvents += 1
        let token = generation
        lock.unlock()
        queue.async { [self] in
            guard isCurrent(token) else { return }
            let tailSamples = mutedFragment ? nil : decoder.flush(
                frameSize: frameSize,
                sampleRate: sampleRate,
                frameFormat: frameFormat,
                gainDB: gainDB
            )
            decoder.reset()
            lock.withLock { if generation == token { fragmentBytes = 0 } }
            deliver { [self] in
                guard finishStreamEvent(token) else { return }
                if let tailSamples, let onDecoded {
                    onDecoded(tailSamples)
                }
                onStop()
            }
        }
    }

    private func finishStreamEvent(_ token: UInt64) -> Bool {
        lock.withLock {
            guard generation == token else { return false }
            pendingStreamEvents -= 1
            return true
        }
    }

    /// Connection cancellation discards pending audio, unlike an ordered stop.
    func reset(peripheral: Bool = false) {
        lock.withLock {
            generation &+= 1
            active = false
            pendingBytes = 0
            pendingStreamEvents = 0
            fragmentBytes = 0
        }
        queue.async { [self] in
            if peripheral { decoder.resetPeripheral() } else { decoder.reset() }
        }
    }

    func synchronize(
        predictor: Int,
        stepIndex: Int,
        frameNumber: UInt16? = nil,
        ignoreContiguousZeroSync: Bool = false
    ) {
        let token = lock.withLock { generation }
        queue.async { [self] in
            guard isCurrent(token) else { return }
            let previousIgnored = decoder.ignoredContiguousZeroSyncCount
            _ = decoder.synchronize(
                predictor: predictor,
                stepIndex: stepIndex,
                frameNumber: frameNumber,
                ignoreContiguousZeroSync: ignoreContiguousZeroSync
            )
            if previousIgnored == 0 && decoder.ignoredContiguousZeroSyncCount == 1 {
                AppLogger.shared.write(
                    "ATVV AUDIO_SYNC ignored_contiguous_zero frame=\(frameNumber ?? 0) action=preserve_adpcm_state"
                )
            }
        }
    }

    @discardableResult
    func append(
        _ data: Data,
        frameSize: Int,
        sampleRate: Double = 16_000,
        frameFormat: ATVVFrameFormat? = nil,
        gainDB: Double,
        muted: Bool = false,
        onDecoded: @escaping @MainActor @Sendable ([Int16]) -> Void
    ) -> Bool {
        guard !data.isEmpty else { return true }
        lock.lock()
        guard active, data.count <= maximumPendingBytes - pendingBytes else { lock.unlock(); return false }
        pendingBytes += data.count
        let token = generation
        lock.unlock()
        queue.async { [self] in
            guard isCurrent(token) else { return }
            var batches = decoder.append(
                data,
                frameSize: frameSize,
                sampleRate: sampleRate,
                frameFormat: frameFormat,
                gainDB: gainDB
            )
            if muted {
                batches.removeAll()
                mutedFragment = decoder.pendingByteCount > 0
            } else if mutedFragment, !batches.isEmpty {
                batches.removeFirst()
                mutedFragment = false
            }
            if batches.isEmpty {
                lock.withLock {
                    if generation == token {
                        pendingBytes -= data.count
                        fragmentBytes = decoder.pendingByteCount
                    }
                }
                return
            }
            lock.withLock { if generation == token { fragmentBytes = decoder.pendingByteCount } }
            let output = batches
            deliver { [self] in
                let shouldDeliver = lock.withLock {
                    guard generation == token else { return false }
                    pendingBytes -= data.count
                    return true
                }
                guard shouldDeliver else { return }
                for samples in output {
                    guard isCurrent(token) else { return }
                    onDecoded(samples)
                }
            }
        }
        return true
    }
}
