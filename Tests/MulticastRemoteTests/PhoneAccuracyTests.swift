import Foundation
import MulticastAudio
import MulticastCalibration
import Testing
@testable import MulticastRemote

// The whole phone path, simulated, in virtual time: the hub's RemoteMicrophone (clock bursts,
// conversion) talking over a made-up Wi-Fi link to a made-up phone whose clock has an offset
// and a drift, whose microphone records at 48 kHz into a RecordingRing with wandering tap
// stamps, held in a hand near a speaker in an echoing room. The same speaker is tuned eight
// times, and once with a Mac-style microphone beside it (no link, steady stamps), and the
// results are compared: before (the clock as it was exchanged first, the raw correlation peak,
// five sweeps within ±2 ms) and after.

/// Gaussian noise, repeatable.
private struct Dice {
    var state: UInt64
    mutating func uniform() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (Double(state >> 11) + 0.5) / Double(1 << 53)
    }
    mutating func gauss() -> Double { sqrt(-2 * log(uniform())) * cos(2 * .pi * uniform()) }
}

/// The world: hub time, the phone's clock, the link, the room.
private final class World: @unchecked Sendable {
    let lock = NSLock()
    var hub = 1000.0                 // seconds, the hub's clock
    var dice: Dice
    var lastExchange = -10.0
    let offset = 4321.987654         // phone clock minus hub clock at hub 0, seconds
    let drift = 37e-6                // the phone's clock runs this much fast
    let speakerLateness = 0.0421     // when the speaker really sounds after it is due
    let phoneBias = 0.0012           // the phone microphone's unreported latency, plus the hand's distance
    let stampJitter = 0.0002         // tap stamps wander this much (± uniform)
    let signal = CalibrationSignal()
    let rate = 48_000.0
    /// Before: the hub's own queues counted as network (stamps where the calibration awaited).
    var hubQueues = false
    /// When the sweep being listened for was due (hub clock), for the made-up phone.
    var pendingDue = 0.0

    init(seed: UInt64) { dice = Dice(state: seed &* 7919 &+ 17) }

    func phone(_ hub: Double) -> Double { hub * (1 + drift) + offset }
    func hubTime(ofPhone p: Double) -> Double { (p - offset) / (1 + drift) }

    func leg(_ minimum: Double) -> Double {
        let u = abs(dice.gauss())
        return minimum + 0.0012 * u * u + (dice.uniform() < 0.03 ? 0.02 * dice.uniform() : 0)
    }

    /// One `.clock` exchange, as the hub's socket sees it.
    func exchange() -> ClockRelation.Exchange {
        lock.lock(); defer { lock.unlock() }
        let dozing = hub - lastExchange > 0.2
        let queued = hubQueues ? 0.0005 * dice.uniform() : 0       // before it left
        let hop = hubQueues ? 0.002 * dice.uniform() : 0           // after it arrived
        let down = leg(0.0016) + (dozing ? 0.1 * dice.uniform() : 0)
        let up = leg(0.0013)
        let t1 = hub - queued
        let t2 = phone(hub + down), t3 = t2 + 0.00008
        let t4 = hub + down + 0.00008 + up + hop
        hub = t4 + 0.0001
        lastExchange = hub
        return .init(t1: UInt64(t1 * 1e9), t2: UInt64(t2 * 1e9), t3: UInt64(t3 * 1e9), t4: UInt64(t4 * 1e9))
    }

    /// What the phone answers to "look for the sweep from `fromPhone` (its clock) for
    /// `seconds`": a recording made for the occasion, put through a RecordingRing.
    func listen(fromPhone: UInt64, seconds: Double, dueHub: Double, envelope: Bool) -> HeardSweep? {
        lock.lock()
        let phase = 2 * Double.pi * dice.uniform()
        let hand = 0.0003 + 0.0005 * dice.uniform()
        var noise = Dice(state: dice.state ^ 0x9E37)
        var jitter = Dice(state: dice.state ^ 0x51ED)
        _ = dice.uniform()
        lock.unlock()
        let start = Double(fromPhone) / 1e9 - 1.0
        let frames = Int((seconds + 1.3) * rate)
        let taper = 0.1 * signal.sweepSeconds
        func sweep(_ t: Double) -> Double {
            guard t >= 0, t < signal.sweepSeconds else { return 0 }
            var w = 1.0
            if t < taper { w = 0.5 - 0.5 * cos(.pi * t / taper) } else if t > signal.sweepSeconds - taper { w = 0.5 - 0.5 * cos(.pi * (signal.sweepSeconds - t) / taper) }
            return w * sin(2 * .pi * (signal.startHz * t + (signal.endHz - signal.startHz) * t * t / (2 * signal.sweepSeconds)) + phase)
        }
        // Sample n is in the air at phone time start + n / rate.
        let samples: [Float] = (0..<frames).map { n in
            let air = hubTime(ofPhone: start + Double(n) / rate)
            var v = 0.004 * noise.gauss()
            for k in -1...1 {
                let t = air - (dueHub + Double(k) * signal.periodSeconds) - speakerLateness
                v += 0.05 * (sweep(t) + 0.45 * sweep(t - hand) + 0.5 * sweep(t - 0.0062) + 0.3 * sweep(t - 0.019))
            }
            return Float(v)
        }
        let ring = RecordingRing(sampleRate: rate, seconds: 6)
        var at = 0
        while at < frames {
            let n = min(4800, frames - at)
            let stamp = start + Double(at) / rate + phoneBias + stampJitter * (2 * jitter.uniform() - 1)
            ring.append(Array(samples[at..<at + n]), hostNanos: UInt64(stamp * 1e9), sampleTime: Double(at))
            at += n
        }
        if envelope { return ring.heard(signal, fromHostNanos: fromPhone, seconds: seconds) }
        guard let r = ring.timedRecording(fromHostNanos: fromPhone, seconds: seconds),
              let a = DelayEstimator(signal: signal, usesEnvelope: false).analyze(r.samples, sampleRate: rate) else { return nil }
        return HeardSweep(arrivalHostNanos: a.arrival.map { r.startHostNanos + UInt64($0.seconds * 1e9) }, strength: a.strength,
                          trace: a.trace, level: a.level)
    }
}

/// What the hub's calibration does with a microphone, without the hub: listen to sweeps due
/// a second apart, and combine.
private func tune(_ world: World, sweeps: Int, minimumAgreeing: Int, tolerance: Double,
                  listen: (_ from: UInt64, _ seconds: Double, _ due: Double) async -> HeardSweep?) async -> DelayMeasurement {
    var delays: [Double?] = []
    let window = 0.15 + 0.6 + world.signal.sweepSeconds
    var due = world.lock.withLock { world.hub } + 1.5
    for _ in 0..<sweeps {
        let from = due - 0.15
        world.lock.withLock { world.hub = max(world.hub, from + window + 0.15) }
        let heard = await listen(UInt64(from * 1e9), window, due)
        delays.append(heard?.arrivalHostNanos.map { Double($0) / 1e9 - due })
        due += world.signal.periodSeconds
    }
    return DelayMeasurement.combine(delays, minimumAgreeing: minimumAgreeing, toleranceSeconds: tolerance)
}

@Suite("Phone accuracy: end to end", .serialized)
struct PhoneAccuracyTests {
    /// The phone path as it is now: RemoteMicrophone with bursts, stamps at the socket.
    private func tuneAfter(seed: UInt64) async throws -> Double {
        let world = World(seed: seed)
        let microphone = RemoteMicrophone(ask: { request, _ in
            switch request {
            case .start: return .started(error: nil)
            case .listen(_, let from, let seconds):
                let due = world.lock.withLock { world.pendingDue }
                return .heard(world.listen(fromPhone: from, seconds: seconds, dueHub: due, envelope: true))
            default: return nil
            }
        }, exchange: { _ in world.exchange() })
        try await microphone.start()
        let m = await tune(world, sweeps: 7, minimumAgreeing: 4, tolerance: 0.0015) { from, seconds, due in
            world.lock.withLock { world.pendingDue = due }
            return await microphone.listen(for: world.signal, fromHostNanos: from, seconds: seconds)
        }
        guard case .measured(let s, _) = m else { throw Unmeasured(m) }
        return s
    }

    /// The phone path as it was: eight exchanges at the start and one before each sweep, the
    /// quickest kept (ClockEstimator), stamped where the calibration awaited them; the raw
    /// correlation peak; five sweeps, three within ±2 ms of their median.
    private func tuneBefore(seed: UInt64) async throws -> Double {
        let world = World(seed: seed)
        world.hubQueues = true
        var clock = ClockEstimator()
        func exchange() {
            let e = world.exchange()
            // ClockEstimator works from the phone's side (hub minus phone); the hub used it as
            // phone minus hub by swapping the roles, which is what this does.
            clock.add(t1: e.t1, t2: e.t2, t3: e.t3, t4: e.t4)
        }
        for _ in 0..<8 { exchange() }
        let m = await tune(world, sweeps: 5, minimumAgreeing: 3, tolerance: 0.002) { from, seconds, due in
            exchange()
            guard let offset = clock.offsetNanos(at: UInt64(world.lock.withLock { world.hub } * 1e9)) else { return nil }
            let fromPhone = UInt64(bitPattern: Int64(bitPattern: from) &+ offset)
            guard var h = world.listen(fromPhone: fromPhone, seconds: seconds, dueHub: due, envelope: false) else { return nil }
            h.arrivalHostNanos = h.arrivalHostNanos.map { UInt64(bitPattern: Int64(bitPattern: $0) &- offset) }
            return h
        }
        guard case .measured(let s, _) = m else { throw Unmeasured(m) }
        return s
    }

    /// The Mac's own microphone beside the same speaker: no link, steady stamps, its own small
    /// unreported latency.
    private func tuneMac(seed: UInt64, macBias: Double) async throws -> Double {
        let world = World(seed: seed)
        let m = await tune(world, sweeps: 7, minimumAgreeing: 4, tolerance: 0.0015) { from, seconds, due in
            // The Mac's clock is the hub's: a "phone" with no offset, no drift, no wander.
            world.macListen(from: from, seconds: seconds, due: due, bias: macBias)
        }
        guard case .measured(let s, _) = m else { throw Unmeasured(m) }
        return s
    }

    struct Unmeasured: Error { var m: DelayMeasurement; init(_ m: DelayMeasurement) { self.m = m } }

    @Test func theSameSpeakerTunedEightTimesAgreesAndMatchesTheMac() async throws {
        var before: [Double] = [], after: [Double] = []
        for seed in 1...8 {
            after.append(try await tuneAfter(seed: UInt64(seed)))
            if let b = try? await tuneBefore(seed: UInt64(seed)) { before.append(b) }
        }
        let world = World(seed: 0)
        let truth = world.speakerLateness + world.phoneBias
        func describe(_ v: [Double]) -> String {
            let e = v.map { ($0 - truth) * 1000 }
            return String(format: "range %.2f ms, error %.2f…%.2f ms (%d runs)", (v.max()! - v.min()!) * 1000, e.min()!, e.max()!, v.count)
        }
        print("phone end to end: before \(describe(before)); after \(describe(after))")
        // Target: the same speaker measured twice with the phone agrees within about 2 ms.
        #expect((after.max()! - after.min()!) < 1e-3, "after: \(describe(after))")
        #expect(after.allSatisfy { abs($0 - truth) < 0.6e-3 }, "after: \(describe(after))")
        #expect((after.max()! - after.min()!) < (before.max()! - before.min()!))

        // And with the Mac's microphone beside it: the same, once the fixed difference between
        // the two microphones is taken out.
        let macBias = 0.0003
        let mac = try await tuneMac(seed: 77, macBias: macBias)
        for phone in after {
            let difference = (phone - mac) - (world.phoneBias - macBias)
            #expect(abs(difference) < 1e-3, "phone and Mac differ by \(difference * 1000) ms beyond their fixed offset")
        }
    }
}

private extension World {
    func macListen(from: UInt64, seconds: Double, due: Double, bias: Double) -> HeardSweep? {
        let rate = self.rate
        let start = Double(from) / 1e9 - 1.0
        let frames = Int((seconds + 1.3) * rate)
        var noise = Dice(state: UInt64(due * 1000))
        let room = signal
        let samples: [Float] = (0..<frames).map { n in
            let air = start + Double(n) / rate
            var v = 0.004 * noise.gauss()
            for k in -1...1 {
                let t = air - (due + Double(k) * room.periodSeconds) - speakerLateness
                v += 0.05 * (room.value(at: t) + 0.5 * room.value(at: t - 0.0062) + 0.3 * room.value(at: t - 0.019))
            }
            return Float(v)
        }
        let ring = RecordingRing(sampleRate: rate, seconds: 6)
        var at = 0
        while at < frames {
            let n = min(512, frames - at)
            ring.append(Array(samples[at..<at + n]), hostNanos: UInt64((start + Double(at) / rate + bias) * 1e9), sampleTime: Double(at))
            at += n
        }
        return ring.heard(signal, fromHostNanos: from, seconds: seconds)
    }
}
