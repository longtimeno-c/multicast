import Foundation
import os

/// The numbers behind one tuning, in the system log (subsystem "io.github.longtimeno-c.multicast",
/// category "calibration"), so a run on real speakers can be read back: Console.app, or
/// `log show --last 10m --predicate 'category == "calibration"' --info`. Numbers only: no
/// names, no addresses, no audio.
public enum CalibrationLog {
    public static let log = Logger(subsystem: "io.github.longtimeno-c.multicast", category: "calibration")

    /// One sweep as a microphone answered it.
    public static func sweep(_ h: HeardSweep, source: String) {
        func ms(_ v: Double?) -> String { v.map { String(format: "%.3f", $0 / 1e6) } ?? "-" }
        let rate = h.sampleRate.map { String(format: "%.0f", $0) } ?? "-"
        let peak = h.peak.map { String(format: "%.3f", $0) } ?? "-"
        log.info("""
            \(source, privacy: .public) sweep: heard \(h.arrivalHostNanos != nil, privacy: .public), strength \(h.strength, format: .fixed(precision: 1), privacy: .public), \
            level \(h.level, format: .fixed(precision: 4), privacy: .public), peak \(peak, privacy: .public), rate \(rate, privacy: .public) Hz, \
            buffer \(h.bufferFrames ?? -1, privacy: .public) frames, stamp jitter \(ms(h.stampJitterNanos), privacy: .public) ms, \
            gaps \(h.gapFrames ?? -1, privacy: .public) frames, input latency \(ms(h.inputLatencyNanos), privacy: .public) ms
            """)
    }
}
