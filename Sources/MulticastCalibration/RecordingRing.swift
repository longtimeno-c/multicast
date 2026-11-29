import Foundation
import os

/// The last few seconds a microphone heard, addressable by time.
///
/// The audio device hands over buffers with the host time of each buffer's first sample and,
/// when it has one, the buffer's position on the device's own sample counter. A calibration
/// asks afterwards for "what was heard from T for one second".
///
/// Samples are kept in a ring indexed by the device's sample counter, so a buffer the device
/// skipped leaves silence in its place rather than pulling every later sample earlier, and a
/// repeated one is not written twice. Time is read off a straight line fitted through every
/// buffer's time mark in the record (host time against frame), not off the one mark nearest
/// the request: a device whose individual buffer stamps wander by
/// a fraction of a millisecond (an iPhone's input tap hands over buffers made of several
/// hardware cycles) then still gives every request the same, steady time base. Marks far off the line (a stamp taken late) are
/// left out of it. How far the rest scatter is reported (`Timing.stampJitterNanos`).
///
/// `append` is called on the device's IO thread; it takes a lock that is only ever held for a
/// copy, which is fine for a measurement that runs for some seconds with nothing else to starve.
public final class RecordingRing: @unchecked Sendable {
    public let sampleRate: Double
    private let capacity: Int

    private struct Mark {
        var frame: Int
        var hostNanos: UInt64
        var frames: Int
    }

    private struct State {
        var samples: [Float]
        /// Frames placed so far; frame `f` lives at `f % capacity`.
        var written = 0
        var marks: [Mark] = []
        var nextMark = 0
        /// The device sample time of frame 0, once known.
        var sampleOrigin: Double?
        /// Frames the device skipped (filled with silence) and repeated (dropped), since start.
        var gapFrames = 0
        var overlapFrames = 0
    }

    private static let markCapacity = 4096
    private let state: OSAllocatedUnfairLock<State>

    public init(sampleRate: Double, seconds: Double) {
        self.sampleRate = sampleRate
        capacity = max(1, Int(sampleRate * seconds))
        state = OSAllocatedUnfairLock(initialState: State(samples: [Float](repeating: 0, count: max(1, Int(sampleRate * seconds)))))
    }

    /// Adds one buffer. `base[i * stride]` is frame `i` (so one channel can be taken out of
    /// interleaved audio); `hostNanos` is when frame 0 was heard; `sampleTime` is frame 0's
    /// place on the device's sample counter when the device gives one (then a skipped or
    /// repeated stretch is put right).
    public func append(_ base: UnsafePointer<Float>, frames: Int, stride: Int = 1, hostNanos: UInt64, sampleTime: Double? = nil) {
        guard frames > 0 else { return }
        let capacity = capacity
        state.withLockUnchecked { s in
            var skip = 0
            if let sampleTime, sampleTime.isFinite {
                if s.sampleOrigin == nil { s.sampleOrigin = sampleTime - Double(s.written) }
                var expected = Int((sampleTime - s.sampleOrigin!).rounded())
                if expected < s.written - frames {
                    // The counter went back further than one buffer could overlap (the device
                    // restarted): count on from here.
                    s.sampleOrigin = sampleTime - Double(s.written)
                    expected = s.written
                }
                if expected > s.written {
                    let gap = expected - s.written
                    if gap > capacity {
                        // Away for longer than the ring holds: nothing before is worth keeping.
                        s.marks.removeAll()
                        s.nextMark = 0
                    }
                    var at = s.written % capacity
                    for _ in 0..<min(gap, capacity) {
                        s.samples[at] = 0
                        at += 1
                        if at == capacity { at = 0 }
                    }
                    s.written = expected
                    s.gapFrames += gap
                } else if expected < s.written {
                    skip = min(frames, s.written - expected)
                    s.overlapFrames += skip
                }
            }
            let mark = Mark(frame: s.written - skip, hostNanos: hostNanos, frames: frames)
            if s.marks.count < Self.markCapacity { s.marks.append(mark) } else { s.marks[s.nextMark] = mark }
            s.nextMark = (s.nextMark + 1) % Self.markCapacity
            guard skip < frames else { return }
            var at = s.written % capacity
            s.samples.withUnsafeMutableBufferPointer { out in
                for i in skip..<frames {
                    out[at] = base[i * stride]
                    at += 1
                    if at == capacity { at = 0 }
                }
            }
            s.written += frames - skip
        }
    }

    public func append(_ samples: [Float], hostNanos: UInt64, sampleTime: Double? = nil) {
        samples.withUnsafeBufferPointer { append($0.baseAddress!, frames: samples.count, hostNanos: hostNanos, sampleTime: sampleTime) }
    }

    /// How the time base of a recording was found.
    public struct Timing: Sendable, Equatable {
        /// Root mean square of the buffer stamps around the fitted line (0 with one mark).
        public var stampJitterNanos: Double
        /// Buffer stamps the line rests on, and those left out as too far off it.
        public var marks: Int
        public var outliers: Int
        /// The typical buffer length, frames.
        public var bufferFrames: Int
        /// Frames the device skipped or repeated since listening began.
        public var gapFrames: Int
        public var overlapFrames: Int
        /// The device's sample rate as measured against the host clock, per nominal second
        /// (1 = exactly nominal); 1 when it couldn't be measured.
        public var rateRatio: Double
    }

    /// `seconds` of what was heard from `fromHostNanos` on, with the exact time of the first
    /// sample returned (at or just after the time asked for). nil when that stretch hasn't all
    /// been recorded yet, or has already been overwritten.
    public func recording(fromHostNanos: UInt64, seconds: Double) -> (samples: [Float], startHostNanos: UInt64)? {
        timedRecording(fromHostNanos: fromHostNanos, seconds: seconds).map { ($0.samples, $0.startHostNanos) }
    }

    public func timedRecording(fromHostNanos: UInt64, seconds: Double) -> (samples: [Float], startHostNanos: UInt64, timing: Timing)? {
        let count = Int(seconds * sampleRate)
        guard count > 0, count <= capacity else { return nil }
        let capacity = capacity, rate = sampleRate
        return state.withLockUnchecked { s in
            let oldest = s.written - capacity
            let marks = s.marks.filter { $0.frame >= oldest && $0.frame < s.written }
            guard let base = Self.timeBase(marks, rate: rate) else { return nil }
            // The first frame at or after the time asked for.
            let first = base.frame(atNanos: Double(fromHostNanos)).rounded(.up)
            guard first.isFinite, first >= Double(max(0, oldest)), first + Double(count) <= Double(s.written) else { return nil }
            let f = Int(first)
            var out = [Float](repeating: 0, count: count)
            var at = f % capacity
            for i in 0..<count {
                out[i] = s.samples[at]
                at += 1
                if at == capacity { at = 0 }
            }
            let start = base.nanos(atFrame: Double(f))
            let sizes = marks.map(\.frames).sorted()
            let timing = Timing(stampJitterNanos: base.jitter, marks: base.used, outliers: base.outliers,
                                bufferFrames: sizes.isEmpty ? 0 : sizes[sizes.count / 2], gapFrames: s.gapFrames,
                                overlapFrames: s.overlapFrames, rateRatio: base.ratePerNominal(rate))
            return (out, UInt64(max(0, start.rounded(.up))), timing)
        }
    }

    /// Host time against frame: a line through the marks, relative to the first mark used so
    /// doubles keep their precision.
    private struct TimeBase {
        var originFrame: Double
        var originNanos: Double
        var nanosPerFrame: Double
        var jitter: Double
        var used: Int
        var outliers: Int

        func nanos(atFrame f: Double) -> Double { originNanos + (f - originFrame) * nanosPerFrame }
        func frame(atNanos t: Double) -> Double { originFrame + (t - originNanos) / nanosPerFrame }
        func ratePerNominal(_ rate: Double) -> Double { (1e9 / rate) / nanosPerFrame }
    }

    private static func timeBase(_ marks: [Mark], rate: Double) -> TimeBase? {
        guard let first = marks.min(by: { $0.frame < $1.frame }) else { return nil }
        let nominal = 1e9 / rate
        let x0 = Double(first.frame), y0 = Double(first.hostNanos)
        // Residual of each mark against the nominal rate through the first mark; the median of
        // those sets where the line passes, so one late stamp can't drag it.
        func residuals(slope: Double, intercept: Double, _ ms: [Mark]) -> [Double] {
            ms.map { Double($0.hostNanos) - y0 - (intercept + slope * (Double($0.frame) - x0)) }
        }
        var slope = nominal, intercept = 0.0
        var r = residuals(slope: slope, intercept: 0, marks)
        intercept = median(r)
        var kept = marks
        // Two rounds: fit, drop what lies well off it, fit again.
        for _ in 0..<2 {
            r = residuals(slope: slope, intercept: intercept, marks)
            let spread = 1.4826 * median(r.map(abs))
            let limit = max(250_000, 4 * spread)
            kept = zip(marks, r).filter { abs($0.1) <= limit }.map(\.0)
            guard kept.count >= 2 else { break }
            var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            for m in kept {
                let x = Double(m.frame) - x0, y = Double(m.hostNanos) - y0
                n += 1; sx += x; sy += y; sxx += x * x; sxy += x * y
            }
            let d = n * sxx - sx * sx
            // A span too short to say anything about the rate keeps the nominal one; a rate
            // more than 0.1 % off isn't a sample clock.
            if d > 0, sxx - sx * sx / n > Double(rate * rate) * 0.01 {
                let s = (n * sxy - sx * sy) / d
                if abs(s / nominal - 1) < 0.001 { slope = s }
            }
            intercept = (sy - slope * sx) / n
        }
        if kept.isEmpty { kept = [first] }
        let final = residuals(slope: slope, intercept: intercept, kept)
        let jitter = kept.count > 1 ? (final.reduce(0) { $0 + $1 * $1 } / Double(kept.count)).squareRoot() : 0
        return TimeBase(originFrame: x0, originNanos: y0 + intercept, nanosPerFrame: slope, jitter: jitter,
                        used: kept.count, outliers: marks.count - kept.count)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted(), n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    func tail(_ count: Int, step: Int) -> [Float] {
        let capacity = capacity
        return state.withLockUnchecked { s in
            let available = min(s.written, capacity, count * step)
            var out: [Float] = []
            out.reserveCapacity(available / step + 1)
            var frame = s.written - available
            while frame < s.written {
                out.append(s.samples[frame % capacity])
                frame += step
            }
            return out
        }
    }
}
