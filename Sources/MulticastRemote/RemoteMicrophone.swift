import Foundation
import MulticastAudio
import MulticastCalibration

/// How the server hands a phone that asked to tune a speaker to whatever runs calibrations (the
/// Mac app wires this to `LocalHub.tuneSpeaker`). Like `RemoteSpeakerHost`: the server itself
/// only knows `HubBackend`, which takes no microphone.
public struct RemoteMicrophoneHost: Sendable {
    /// Start tuning `speakerID`, listening with `microphone`. `microphoneID` identifies the
    /// phone across sessions ("phone:" + its remote id), `name` is what to show for it. Throws
    /// what a command would (unknown speaker, another tuning running).
    public var tune: @Sendable (_ speakerID: String, _ microphone: any CalibrationMicrophone, _ microphoneID: String, _ name: String) async throws -> Void

    public init(tune: @escaping @Sendable (String, any CalibrationMicrophone, String, String) async throws -> Void) {
        self.tune = tune
    }
}

/// A paired phone's microphone, as the hub sees it: every call is a question over the link,
/// answered by the phone (`RemoteHubBackend.setCalibrationMicrophone`). The phone records and
/// looks for the sweep itself; what comes back is when it arrived, never audio.
///
/// The phone has its own clock. When listening starts, and again right before every question
/// about a sweep, the hub makes a burst of NTP-style exchanges with it (`MicrophoneRequest.clock`)
/// and keeps the quickest of each burst (`ClockRelation`): the first exchange of a burst wakes
/// the phone's Wi-Fi radio, the rest find it awake. Through all the bursts of one tuning a line
/// is fitted (the two crystals drift apart by tens of microseconds a second), and each sweep is
/// converted with that line read at the moment of the sweep. The exchanges are timed where the
/// question leaves and the answer arrives at the hub's socket (`exchange`), not where the
/// calibration's code happens to await them, so how busy the hub is doesn't count as network.
final class RemoteMicrophone: CalibrationMicrophone, @unchecked Sendable {
    typealias Ask = @Sendable (_ request: MicrophoneRequest, _ timeout: TimeInterval) async -> MicrophoneAnswer?
    /// One timed `.clock` exchange: the hub's clock as the question left and as the answer
    /// arrived, the phone's in the answer.
    typealias Exchange = @Sendable (_ timeout: TimeInterval) async -> ClockRelation.Exchange?

    private let ask: Ask
    private let exchange: Exchange
    private let now: @Sendable () -> UInt64
    private let relation = Locked(ClockRelation())
    /// Exchanges per burst.
    let burstSize: Int

    init(ask: @escaping Ask, exchange: Exchange? = nil, burstSize: Int = 12,
         now: @escaping @Sendable () -> UInt64 = { HostClock.nowNanos() }) {
        self.ask = ask
        self.now = now
        self.burstSize = max(1, burstSize)
        self.exchange = exchange ?? { [ask, now] timeout in
            let sent = now()
            guard case .clock(let received, let answered)? = await ask(.clock, timeout) else { return nil }
            return ClockRelation.Exchange(t1: sent, t2: received, t3: answered, t4: now())
        }
    }

    func access(ask shouldAsk: Bool) async -> MicrophoneAccess {
        // Asking waits for a person at the phone.
        if case .access(let status)? = await ask(.access(ask: shouldAsk), shouldAsk ? 120 : 5) { return status }
        return .denied
    }

    struct Unreachable: Error {}
    struct Refused: Error { var message: String }

    func start() async throws {
        guard case .started(let error)? = await ask(.start, 8) else { throw Unreachable() }
        if let error { throw Refused(message: error) }
        relation.withLock { $0.reset() }
        guard await burst() != nil else { throw Unreachable() }
    }

    func stop() async { _ = await ask(.stop, 2) }

    /// A burst of exchanges back to back, kept as one point of the clock relation.
    @discardableResult
    private func burst() async -> ClockRelation.Burst? {
        var exchanges: [ClockRelation.Exchange] = []
        for _ in 0..<burstSize {
            guard let e = await exchange(1) else { continue }
            exchanges.append(e)
        }
        let b = relation.withLock { $0.add(burst: exchanges) }
        if let b {
            CalibrationLog.log.info("clock burst: \(b.count, privacy: .public)/\(self.burstSize, privacy: .public) exchanges, best round trip \(Double(b.best.delay) / 1e6, format: .fixed(precision: 3), privacy: .public) ms, median \(Double(b.medianDelay) / 1e6, format: .fixed(precision: 3), privacy: .public) ms")
        } else {
            CalibrationLog.log.info("clock burst: no exchange answered")
        }
        return b
    }

    /// The clock relation at hub time `hubNanos`.
    func estimate(at hubNanos: UInt64) -> ClockRelation.Estimate? { relation.value.estimate(at: hubNanos) }

    func listen(for signal: CalibrationSignal, fromHostNanos: UInt64, seconds: Double) async -> HeardSweep? {
        await burst()
        let middle = fromHostNanos + UInt64(max(0, seconds) * 5e8)
        guard let clock = estimate(at: middle) else { return nil }
        let offset = clock.offsetNanos
        let fromPhone = UInt64(bitPattern: Int64(bitPattern: fromHostNanos) &+ offset)
        guard case .heard(var heard?)? = await ask(.listen(signal: signal, fromNanos: fromPhone, seconds: seconds), 5) else { return nil }
        heard.arrivalHostNanos = heard.arrivalHostNanos.map { UInt64(bitPattern: Int64(bitPattern: $0) &- offset) }
        heard.clockScatterNanos = clock.scatterNanos
        heard.clockUncertaintyNanos = clock.uncertaintyNanos
        CalibrationLog.log.info("phone clock: \(clock.bursts, privacy: .public) bursts, drift \(clock.driftPPM, format: .fixed(precision: 2), privacy: .public) ppm, scatter \(clock.scatterNanos / 1e6, format: .fixed(precision: 3), privacy: .public) ms, bound \(clock.uncertaintyNanos / 1e6, format: .fixed(precision: 3), privacy: .public) ms")
        CalibrationLog.sweep(heard, source: "phone")
        return heard
    }
}

/// The phone's side: answers the hub's questions with the phone's own microphone.
struct MicrophoneResponder: Sendable {
    var microphone: (any CalibrationMicrophone)?

    /// `received`: the phone's clock when the question arrived.
    func answer(_ request: MicrophoneRequest, received: UInt64) async -> MicrophoneAnswer {
        switch request {
        case .clock:
            return .clock(receivedNanos: received, sentNanos: HostClock.nowNanos())
        case .access(let ask):
            return .access(await microphone?.access(ask: ask) ?? .denied)
        case .start:
            guard let microphone else { return .started(error: "This device has no microphone to listen with.") }
            do {
                try await microphone.start()
                return .started(error: nil)
            } catch {
                return .started(error: "The microphone couldn\u{2019}t be used.")
            }
        case .stop:
            await microphone?.stop()
            return .stopped
        case .listen(let signal, let fromNanos, let seconds):
            // What the hub asks is bounded: a short sweep, a window of a second or two.
            guard seconds > 0, seconds <= 5, signal.sweepSeconds > 0, signal.sweepSeconds <= 2 else { return .heard(nil) }
            return .heard(await microphone?.listen(for: signal, fromHostNanos: fromNanos, seconds: seconds))
        }
    }
}
