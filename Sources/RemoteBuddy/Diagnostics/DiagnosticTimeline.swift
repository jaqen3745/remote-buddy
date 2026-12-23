import Foundation

/// Measure at the call site, not when the asynchronous logger writes the line.
struct DiagnosticTimeline: Sendable {
    let label: String
    private let start = DispatchTime.now()

    func mark(_ stage: String) {
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        AppLogger.shared.write("\(label) stage=\(stage) elapsed_ms=\(elapsed)")
    }

    // The keyboard filter shares this run loop. Keep only one probe pending, for launch only.
    func checkMainQueue() {
        guard AppLogger.shared.isEnabled else { return }
        let deadline = DispatchTime.now() + .milliseconds(50)
        DispatchQueue.main.asyncAfter(deadline: deadline) {
            guard AppLogger.shared.isEnabled else { return }
            let now = DispatchTime.now()
            let delay = Self.delayMilliseconds(deadline: deadline, now: now)
            if delay >= 50 { mark("main_queue_late delay_ms=\(delay)") }
            if now < start + .seconds(5) {
                checkMainQueue()
            } else {
                mark("main_queue_probe_complete")
            }
        }
    }

    static func delayMilliseconds(deadline: DispatchTime, now: DispatchTime) -> UInt64 {
        guard now > deadline else { return 0 }
        return (now.uptimeNanoseconds - deadline.uptimeNanoseconds) / 1_000_000
    }
}
