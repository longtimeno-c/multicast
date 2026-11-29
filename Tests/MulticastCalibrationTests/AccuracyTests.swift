import Foundation
import Testing
@testable import MulticastCalibration

// How exact a phone's measurement is, term by term, on made-up but unkind inputs: a link with
// jittery, lopsided delays; a phone clock with an offset and a drift; tap buffers whose stamps
// wander; a recording at 48 kHz with the hand's reflection, the room's echo and noise. Each
// test measures the error before and after the change that addressed it, prints both, and
// holds the "after" to the target.

/// The sweep as a speaker, a room and a hand turn it: `phase` rotates it (how a speaker and a
/// microphone shift the phase of what they carry), echoes are later, weaker copies.
func roomRecording(signal: CalibrationSignal, sampleRate: Double, seconds: Double, delay: Double, level: Double = 0.05,
                   phase: Double = 0, echoes: [(after: Double, gain: Double)] = [], noise: Double = 0, seed: UInt64 = 1) -> [Float] {
    var generator = SeededNoise(seed: seed)
    let taper = 0.1 * signal.sweepSeconds
    func sweep(_ t: Double) -> Double {
        guard t >= 0, t < signal.sweepSeconds else { return 0 }
        var window = 1.0
        if t < taper { window = 0.5 - 0.5 * cos(.pi * t / taper) }
        else if t > signal.sweepSeconds - taper { window = 0.5 - 0.5 * cos(.pi * (signal.sweepSeconds - t) / taper) }
        let p = 2 * Double.pi * (signal.startHz * t + (signal.endHz - signal.startHz) * t * t / (2 * signal.sweepSeconds))
        return window * sin(p + phase)
    }
    return (0..<Int(seconds * sampleRate)).map { i in
        let t = Double(i) / sampleRate
        var v = noise * generator.next() + level * sweep(t - delay)
        for e in echoes { v += level * e.gain * sweep(t - delay - e.after) }
        return Float(v)
    }
}

func statistics(_ errors: [Double]) -> (mean: Double, sd: Double, worst: Double) {
    let mean = errors.reduce(0, +) / Double(errors.count)
    let sd = (errors.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(errors.count)).squareRoot()
    return (mean, sd, errors.map(abs).max() ?? 0)
}

@Suite("Phone accuracy: estimator")
struct EstimatorAccuracyTests {
    /// A phone held in a hand, half a metre from the speaker: each sweep the speaker and
    /// microphone turn the phase a little differently, the hand and body throw back a strong
    /// copy a fraction of a millisecond later, the room an echo later still.
    @Test func theEnvelopeDoesNotHopBetweenCrests() throws {
        let signal = CalibrationSignal(), rate = 48_000.0
        var dice = SeededNoise(seed: 99)
        var raw: [Double] = [], envelope: [Double] = []
        for n in 0..<40 {
            let delay = 0.150 + Double(n) * 0.0000137
            let phase = 2 * Double.pi * (0.5 + 0.5 * tanh(dice.next()))
            let hand = 0.0004 + 0.0003 * abs(dice.next())
            let samples = roomRecording(signal: signal, sampleRate: rate, seconds: 0.9, delay: delay, phase: phase,
                                        echoes: [(hand, 0.45), (0.0062, 0.5), (0.019, 0.3)], noise: 0.004, seed: UInt64(n + 1))
            let before = try #require(DelayEstimator(signal: signal, usesEnvelope: false).arrival(in: samples, sampleRate: rate))
            let after = try #require(DelayEstimator(signal: signal).arrival(in: samples, sampleRate: rate))
            raw.append(before.seconds - delay)
            envelope.append(after.seconds - delay)
        }
        let b = statistics(raw), a = statistics(envelope)
        print("estimator, hand-held at 48 kHz: raw-peak sd \(b.sd * 1e3) ms worst \(b.worst * 1e3) ms; envelope sd \(a.sd * 1e3) ms worst \(a.worst * 1e3) ms (mean \(a.mean * 1e3) ms)")
        #expect(a.sd < 0.03e-3, "envelope sd \(a.sd * 1e3) ms")
        #expect(a.worst < 0.15e-3, "envelope worst \(a.worst * 1e3) ms")
        #expect(a.sd < b.sd / 2, "the envelope should vary much less than the raw peak")
    }

    @Test func aClippedNearbySweepIsStillTimedRight() throws {
        let signal = CalibrationSignal(), rate = 48_000.0
        var samples = roomRecording(signal: signal, sampleRate: rate, seconds: 0.9, delay: 0.2001, level: 3, noise: 0.01)
        for i in samples.indices { samples[i] = max(-1, min(1, samples[i])) }
        let found = try #require(DelayEstimator(signal: signal).arrival(in: samples, sampleRate: rate))
        #expect(abs(found.seconds - 0.2001) < 0.05e-3)
    }
}

@Suite("Phone accuracy: clock relation")
struct ClockRelationTests {
    /// Phone clock = hub × (1 + drift) + offset. The link: about 1.5 ms each way at best, plus
    /// Wi-Fi's bursts of extra delay, and a dozing radio that holds the first question of a
    /// burst towards the phone for up to a beacon interval.
    struct Link {
        var offset: Double = 7300.123456
        var driftPPM = 31.0
        var dice = SeededNoise(seed: 5)
        var lastExchange: Double = 0

        func phone(_ hub: Double) -> Double { hub * (1 + driftPPM * 1e-6) + offset }

        mutating func leg(_ minimum: Double) -> Double {
            let u = abs(dice.next())
            return minimum + 0.0012 * u * u + (abs(dice.next()) > 2.2 ? 0.015 * abs(dice.next()) : 0)
        }

        mutating func exchange(at hub: inout Double) -> ClockRelation.Exchange {
            let dozing = hub - lastExchange > 0.2
            let down = leg(0.0016) + (dozing ? 0.1 * abs(tanh(dice.next())) : 0)
            let up = leg(0.0013)
            let t1 = hub, t2 = phone(hub + down), t3 = t2 + 0.00006
            let held = t3 - t2
            let t4 = hub + down + held / (1 + driftPPM * 1e-6) + up
            hub = t4 + 0.0002
            lastExchange = hub
            return ClockRelation.Exchange(t1: UInt64(t1 * 1e9), t2: UInt64(t2 * 1e9), t3: UInt64(t3 * 1e9), t4: UInt64(t4 * 1e9))
        }
    }

    @Test func burstsWithTheQuickestExchangeAndADriftLineRecoverTheClock() {
        var errorsAfter: [Double] = [], errorsBefore: [Double] = []
        for run in 0..<20 {
            var link = Link(dice: SeededNoise(seed: UInt64(run) + 11))
            var hub = 100.0
            var relation = ClockRelation()
            // Before: eight exchanges at the start, one before each sweep, the quickest kept.
            var before: [ClockRelation.Exchange] = (0..<8).map { _ in link.exchange(at: &hub) }
            relation.add(burst: (0..<12).map { _ in link.exchange(at: &hub) })
            for sweep in 0..<7 {
                hub += 0.9
                before.append(link.exchange(at: &hub))
                relation.add(burst: (0..<12).map { _ in link.exchange(at: &hub) })
                let at = hub - 0.5
                let truth = link.phone(at) - at
                let e = relation.estimate(at: UInt64(at * 1e9))!
                errorsAfter.append(Double(e.offsetNanos) / 1e9 - truth)
                let best = before.compactMap(\.sample).min { $0.delay < $1.delay }!
                errorsBefore.append(Double(best.offset) / 1e9 - truth)
                if sweep == 6 { #expect(abs(e.driftPPM - link.driftPPM) < 15, "drift \(e.driftPPM) ppm") }
            }
        }
        let a = statistics(errorsAfter), b = statistics(errorsBefore)
        print("clock: before sd \(b.sd * 1e3) ms worst \(b.worst * 1e3) ms; after sd \(a.sd * 1e3) ms worst \(a.worst * 1e3) ms")
        #expect(a.worst < 0.35e-3, "worst clock error \(a.worst * 1e3) ms")
        #expect(a.worst < b.worst)
    }

    @Test func nonsenseIsLeftOutAndOneBurstIsEnoughToStart() {
        var relation = ClockRelation()
        #expect(relation.estimate(at: 0) == nil)
        #expect(relation.add(burst: [.init(t1: 10, t2: 5, t3: 4, t4: 20)]) == nil)
        relation.add(burst: [.init(t1: 1_000_000, t2: 5_000_000_500, t3: 5_000_000_600, t4: 2_000_100)])
        let e = relation.estimate(at: 1_500_000)!
        #expect(e.offsetNanos == 4_998_500_500 && e.driftPPM == 0 && e.bursts == 1)
        #expect(abs(e.uncertaintyNanos - 500_000) < 1)
    }

    @Test func aBurstThatWasSlowThroughoutIsNotBelieved() {
        var relation = ClockRelation()
        relation.add(burst: [.init(t1: 0, t2: 1_000_000, t3: 1_000_000, t4: 2_000_000)])            // 2 ms, offset 0
        relation.add(burst: [.init(t1: 3_000_000_000, t2: 3_030_000_000, t3: 3_030_000_000, t4: 3_040_000_000)]) // 40 ms, lopsided
        #expect(relation.trusted.count == 1)
        #expect(relation.estimate(at: 3_000_000_000)?.offsetNanos == 0)
    }
}

@Suite("Phone accuracy: recording ring")
struct RingAccuracyTests {
    /// Tap buffers of 4800 frames whose stamps wander by up to ±0.4 ms (an iPhone's input tap
    /// is made of several hardware cycles); every request is placed off the fitted line.
    @Test func wanderingStampsAreAveragedAway() throws {
        let rate = 48_000.0
        var dice = SeededNoise(seed: 3)
        let ring = RecordingRing(sampleRate: rate, seconds: 6)
        let start: UInt64 = 50_000_000_000
        func truth(_ frame: Int) -> Double { Double(start) + Double(frame) * 1e9 / rate }
        var stamps: [(frame: Int, host: Double)] = []
        for b in 0..<55 {
            let frame = b * 4800
            let stamp = truth(frame) + 0.4e6 * tanh(dice.next())
            stamps.append((frame, stamp))
            // Every sample is its own frame number, so what comes back says where it is from.
            ring.append((frame..<frame + 4800).map { Float($0) }, hostNanos: UInt64(stamp), sampleTime: Double(1_000_000 + frame))
        }
        var before: [Double] = [], after: [Double] = []
        var timing: RecordingRing.Timing?
        for k in 0..<30 {
            let asked = start + UInt64(1_000_000_000 + k * 70_000_000)
            let r = try #require(ring.timedRecording(fromHostNanos: asked, seconds: 0.5))
            let frame = Int(try #require(r.samples.first))
            after.append((Double(r.startHostNanos) - truth(frame)) / 1e9)
            // Before: the stamp of the latest buffer that began at or before the request.
            let mark = stamps.last { $0.host <= Double(asked) }!
            before.append((mark.host - truth(mark.frame)) / 1e9)
            timing = r.timing
        }
        let a = statistics(after), b = statistics(before)
        print("ring stamps ±0.4 ms: before (nearest stamp) sd \(b.sd * 1e3) ms worst \(b.worst * 1e3) ms; after (fitted line) sd \(a.sd * 1e3) ms worst \(a.worst * 1e3) ms; jitter reported \((timing?.stampJitterNanos ?? 0) / 1e6) ms")
        // The line through 55 stamps this scattered is good to a tenth of their scatter in the
        // middle and about half of it at the ends of the record.
        #expect(a.sd < 0.03e-3 && a.worst < 0.12e-3, "fitted line off by up to \(a.worst * 1e3) ms")
        #expect(b.worst > 0.2e-3)
        let t = try #require(timing)
        #expect(t.stampJitterNanos > 0.1e6 && t.stampJitterNanos < 0.4e6)
        #expect(t.bufferFrames == 4800 && t.gapFrames == 0 && t.marks + t.outliers == 55)
    }

    @Test func aSkippedBufferLeavesSilenceInsteadOfShiftingWhatFollows() throws {
        let rate = 1000.0
        let ring = RecordingRing(sampleRate: rate, seconds: 2)
        // Frames 0..<100, then the device skips 100..<150, then 150..<300.
        ring.append((0..<100).map { Float($0) }, hostNanos: 0, sampleTime: 5000)
        ring.append((150..<300).map { Float($0) }, hostNanos: 150_000_000, sampleTime: 5150)
        let r = try #require(ring.timedRecording(fromHostNanos: 140_000_000, seconds: 0.02))
        #expect(r.samples == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + (150..<160).map { Float($0) })
        #expect(r.timing.gapFrames == 50)
        // A repeated stretch isn't written twice.
        ring.append((290..<310).map { Float($0) }, hostNanos: 290_000_000, sampleTime: 5290)
        let s = try #require(ring.timedRecording(fromHostNanos: 295_000_000, seconds: 0.01))
        #expect(s.samples == (295..<305).map { Float($0) })
        #expect(s.timing.overlapFrames == 10)
        // A counter that starts again from zero (the device restarted) doesn't stop the recording.
        ring.append((310..<400).map { Float($0) }, hostNanos: 310_000_000, sampleTime: 0)
        let t = try #require(ring.timedRecording(fromHostNanos: 380_000_000, seconds: 0.01))
        #expect(t.samples == (380..<390).map { Float($0) })
    }

    @Test func aLateStampIsLeftOutOfTheLine() throws {
        let rate = 48_000.0
        let ring = RecordingRing(sampleRate: rate, seconds: 4)
        for b in 0..<40 {
            let frame = b * 480
            var host = UInt64(Double(frame) * 1e9 / rate) + 1_000_000_000
            if b == 20 { host += 8_000_000 }
            ring.append([Float](repeating: 0, count: 480), hostNanos: host, sampleTime: Double(frame))
        }
        let r = try #require(ring.timedRecording(fromHostNanos: 1_200_000_000, seconds: 0.1))
        #expect(r.timing.outliers == 1)
        #expect(abs(Double(r.startHostNanos) - 1_200_000_000) <= 21_000)
    }
}

@Suite("Phone accuracy: combining sweeps")
struct CombineAccuracyTests {
    @Test func strayButCloseSweepsAreLeftOutByTheirDeviation() {
        // Five agree within 0.2 ms; one is 1.2 ms off (inside the old ±2 ms tolerance).
        let m = DelayMeasurement.combine([0.1001, 0.1002, 0.1000, 0.1012, 0.1001, 0.1003, nil], minimumAgreeing: 4, toleranceSeconds: 0.0015)
        guard case .measured(let seconds, let spread) = m else { Issue.record("got \(m)"); return }
        #expect(abs(seconds - 0.1001) < 1e-9)
        #expect(abs(spread - 0.0003) < 1e-9)
    }

    @Test func sweepsThatAgreeOnlyLooselyAreNotEnough() {
        #expect(DelayMeasurement.combine([0.100, 0.1018, 0.1036, 0.1054, 0.1072], minimumAgreeing: 4, toleranceSeconds: 0.0015) == .inconsistent)
    }
}
