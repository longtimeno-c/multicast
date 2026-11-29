import Foundation

/// How a remote microphone's clock relates to the hub's, from NTP-style exchanges made in
/// short bursts over the link (`.clock` questions), for converting the moment a phone heard a
/// sweep onto the hub's clock.
///
/// One exchange: the hub asks at `t1` (its clock), the phone receives at `t2` and answers at
/// `t3` (its clock), the hub has the answer at `t4`. Then
///
///     offset = ((t2 − t1) + (t3 − t4)) / 2        phone clock minus hub clock
///     delay  = (t4 − t1) − (t3 − t2)              time on the network, both ways
///
/// and the offset is wrong by half the difference between the two directions, which is at
/// most half the delay. Wi-Fi only ever adds delay, in bursts and mostly towards a phone whose
/// radio is dozing, so within a burst of exchanges made back to back (the first wakes the
/// radio) the one with the least delay is the truthful one. Each burst keeps only that one.
///
/// Bursts are made around every sweep of a tuning. A burst whose best exchange still took much
/// longer than the best seen in this tuning is left out (the link was busy all through it).
/// With two or more bursts a few seconds apart a straight line is fitted through the rest
/// (offset against hub time, the better bursts counting for more): its slope is the drift
/// between the two crystals, tens of parts per million, which over a tuning's ten seconds is a
/// few hundred microseconds. Read at the moment of a sweep, the line gives that sweep's offset.
///
/// Pure arithmetic, all times in nanoseconds; no clock of its own.
public struct ClockRelation: Sendable, Equatable {
    public struct Exchange: Sendable, Equatable {
        public var t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64
        public init(t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64) {
            self.t1 = t1
            self.t2 = t2
            self.t3 = t3
            self.t4 = t4
        }

        /// nil when the numbers can't be right (an answer before its question).
        public var sample: Sample? {
            guard t4 >= t1, t3 >= t2, t4 - t1 >= t3 - t2 else { return nil }
            let delay = (t4 - t1) - (t3 - t2)
            let a = Int64(bitPattern: t2 &- t1), b = Int64(bitPattern: t3 &- t4)
            // Halve before adding so two large same-sign values can't overflow.
            let offset = a / 2 + b / 2 + (a % 2 + b % 2) / 2
            return Sample(hub: t1 + (t4 - t1) / 2, offset: offset, delay: delay)
        }
    }

    public struct Sample: Sendable, Equatable {
        /// Hub time halfway through the exchange.
        public var hub: UInt64
        /// Phone clock minus hub clock.
        public var offset: Int64
        /// Round trip less the time the phone held the question.
        public var delay: UInt64
    }

    /// What one burst came to.
    public struct Burst: Sendable, Equatable {
        /// The exchange with the least delay.
        public var best: Sample
        /// Exchanges that made sense, of those tried.
        public var count: Int
        /// The median delay of the burst: how busy the link was.
        public var medianDelay: UInt64
    }

    /// Exchanges that took longer than this say nothing useful.
    public var maxDelayNanos: UInt64 = 250_000_000
    /// A burst is used when its best delay is within this of the best burst's, times two.
    public var slackNanos: UInt64 = 1_000_000
    /// Bursts this far apart, at least, before a drift is fitted.
    public var minSpanForDriftNanos: UInt64 = 2_000_000_000
    /// Steeper than this is noise, not two crystals.
    public var maxDriftPPM = 200.0

    public private(set) var bursts: [Burst] = []

    public init() {}

    public mutating func reset() { bursts.removeAll() }

    /// Adds one burst; returns what it came to, or nil when none of its exchanges made sense.
    @discardableResult
    public mutating func add(burst exchanges: [Exchange]) -> Burst? {
        let samples = exchanges.compactMap(\.sample).filter { $0.delay <= maxDelayNanos }
        guard let best = samples.min(by: { $0.delay < $1.delay }) else { return nil }
        let delays = samples.map(\.delay).sorted()
        let burst = Burst(best: best, count: samples.count, medianDelay: delays[delays.count / 2])
        bursts.append(burst)
        return burst
    }

    /// The least delay of any burst.
    public var floorNanos: UInt64? { bursts.map(\.best.delay).min() }

    /// The bursts the estimate rests on.
    public var trusted: [Sample] {
        guard let floor = floorNanos else { return [] }
        let limit = floor * 2 + slackNanos
        return bursts.map(\.best).filter { $0.delay <= limit }
    }

    public struct Estimate: Sendable, Equatable {
        /// Phone clock minus hub clock at the hub time asked about.
        public var offsetNanos: Int64
        /// How much faster the phone's clock runs, parts per million (0 when not fitted).
        public var driftPPM: Double
        /// How wrong the offset can be: half the best delay among the bursts used, plus how far
        /// those bursts lie from the line.
        public var uncertaintyNanos: Double
        /// The second part of that alone: how far the bursts disagree among themselves, which
        /// is what changes from one sweep to the next.
        public var scatterNanos: Double
        /// Bursts the estimate rests on.
        public var bursts: Int
    }

    /// The relation at hub time `hub`; nil before the first burst.
    public func estimate(at hub: UInt64) -> Estimate? {
        let s = trusted
        guard let first = s.first, let floor = floorNanos else { return nil }
        let bound = Double(floor) / 2
        guard s.count >= 2, let last = s.last, last.hub > first.hub, last.hub - first.hub >= minSpanForDriftNanos,
              let line = Self.fit(s, floor: Double(floor), maxSlope: maxDriftPPM * 1e-6) else {
            // No drift yet: the best exchange, and how far the others are from it.
            let best = s.min { $0.delay < $1.delay }!
            let scatter = s.count > 1 ? Self.rms(s.map { Double($0.offset &- best.offset) }) : 0
            return Estimate(offsetNanos: best.offset, driftPPM: 0, uncertaintyNanos: bound + scatter, scatterNanos: scatter, bursts: s.count)
        }
        let at = line.intercept + line.slope * (Double(hub) - Double(first.hub))
        let residuals = s.map { Double($0.offset &- first.offset) - (line.intercept + line.slope * (Double($0.hub) - Double(first.hub))) }
        let scatter = Self.rms(residuals)
        return Estimate(offsetNanos: first.offset &+ Int64(at.rounded()), driftPPM: line.slope * 1e6,
                        uncertaintyNanos: bound + scatter, scatterNanos: scatter, bursts: s.count)
    }

    /// Weighted least squares through the samples, relative to the first (so doubles keep
    /// nanosecond precision). A sample can be wrong by at most half of what its delay exceeds
    /// the floor by, so samples near the floor count for much more.
    static func fit(_ s: [Sample], floor: Double, maxSlope: Double) -> (slope: Double, intercept: Double)? {
        let first = s[0]
        var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
        for p in s {
            let x = Double(p.hub) - Double(first.hub)
            let y = Double(p.offset &- first.offset)
            let excess = Double(p.delay) - floor + 200_000
            let w = 4e10 / (excess * excess)
            n += w
            sx += w * x
            sy += w * y
            sxx += w * x * x
            sxy += w * x * y
        }
        let denominator = n * sxx - sx * sx
        guard denominator > 0 else { return nil }
        let slope = (n * sxy - sx * sy) / denominator
        guard abs(slope) <= maxSlope else { return nil }
        return (slope, (sy - slope * sx) / n)
    }

    static func rms(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : (values.reduce(0) { $0 + $1 * $1 } / Double(values.count)).squareRoot()
    }
}
