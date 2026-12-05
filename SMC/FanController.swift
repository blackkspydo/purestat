//
//  FanController.swift
//  SMC
//
//  Decides what the privileged helper does with the fans. It owns the lease, the sleep
//  latch, the fault latch and the curve loop. It performs no I/O of its own: hardware is
//  reached through FanHardware, so every rule here can be tested without a real fan.
//
//  Not thread-safe. The helper calls every method from one serial queue.
//

import Foundation

public protocol FanHardware {
    func fanCount() -> Int?
    /// The fan's own minimum and maximum RPM.
    func fanRange(_ id: Int) -> (min: Double, max: Double)?
    func temperature(_ key: String) -> Double?
    /// Raw mode value: 0 automatic, 1 forced.
    func fanMode(_ id: Int) -> Int?
    func fanTarget(_ id: Int) -> Double?
    /// Puts the fan in forced mode at this target.
    func force(_ id: Int, rpm: Int) -> Bool
    /// Puts the fan in forced mode without changing its target.
    func forceMode(_ id: Int) -> Bool
    /// Hands the fan back to the system. True only when confirmed.
    func release(_ id: Int) -> Bool
}

public struct FanControlStatus: Codable, Equatable {
    public enum State: String, Codable {
        case idle, manual, curve
    }
    public var state: State
    /// True while the curve itself is holding the fans (false while it leaves them to the system).
    public var curveControlling: Bool
    public var sleeping: Bool
    /// Why control was dropped, until the next successful command.
    public var fault: String?
    public var temperature: Double?
    public var targets: [Int: Int]
    /// A hand-back that has not been confirmed yet and is being retried.
    public var releasePending: Bool
}

public final class FanController {
    public typealias Client = AnyHashable

    public enum Rejection: String, Error {
        case sleeping = "the system is going to sleep"
        case invalidFan = "unknown fan"
        case invalidConfig = "curve settings are not valid"
        case invalidSensors = "no usable temperature sensor was selected"
        case unreadableSensor = "a selected sensor cannot be read"
        case unusableFanRange = "the fan's speed range cannot be read"
        case writeFailed = "the fan did not accept the change"
        case releasePending = "fans are still being handed back"
        case busy = "another app is controlling the fans through this helper"
        case heldByAnother = "another program is controlling this fan"
        case persistFailed = "the helper could not record that it holds the fan"
    }

    /// Reasons for a hand-back that are no fault: the app may start the curve again afterwards.
    public static let sleepReason = "the system went to sleep"
    public static let leaseReason = "the app stopped responding"

    private let hardware: FanHardware
    private let leaseDuration: TimeInterval
    /// Records on disk which fans this helper is responsible for (held, or still being handed
    /// back), so a later helper process can finish the job if this one dies. Returns false when
    /// the record could not be written; a fan is never forced without it.
    public var persistHolding: (([Int]) -> Bool)?
    public var log: (String) -> Void = { _ in }

    private var state: FanControlStatus.State = .idle
    private var owner: Client?
    private var lastRenewal: TimeInterval = 0
    private var sleeping: Bool = false
    private var fault: String?

    /// Fans this helper has put in forced mode, with the last target it wrote (nil when unknown).
    private var held: [Int: Int?] = [:]
    /// Fans whose hand-back failed and must be retried.
    private var pendingRelease: Set<Int> = []
    private var lastPersisted: [Int] = []

    private var engine: FanCurveEngine?
    private var sensors: [String] = []
    private var guardSensors: [String] = []
    private var lastTemperature: Double?

    public init(hardware: FanHardware, leaseDuration: TimeInterval = 10) {
        self.hardware = hardware
        self.leaseDuration = leaseDuration
    }

    public var isIdle: Bool {
        self.state == .idle && self.held.isEmpty && self.pendingRelease.isEmpty
    }

    public var status: FanControlStatus {
        FanControlStatus(
            state: self.state,
            curveControlling: self.engine?.controlling ?? false,
            sleeping: self.sleeping,
            fault: self.fault,
            temperature: self.lastTemperature,
            targets: self.held.compactMapValues { $0 },
            releasePending: !self.pendingRelease.isEmpty
        )
    }

    // MARK: - startup

    /// Called once when the helper starts, with the fans a previous helper process was
    /// responsible for when it died. Only those are touched, so another fan tool is left alone.
    public func recover(fans: [Int]) {
        let ids = Set(fans.filter { (0...9).contains($0) })
        guard !ids.isEmpty else { return }
        self.log("previous helper exited while holding fans \(ids.sorted()); handing them back")
        self.lastPersisted = ids.sorted()
        for id in ids.sorted() where !self.hardware.release(id) {
            self.pendingRelease.insert(id)
        }
        self.persist()
    }

    // MARK: - commands from the app

    public func setManualMode(_ id: Int, forced: Bool, from client: Client, at now: TimeInterval) -> Result<Void, Rejection> {
        if let rejection = self.admit(id: id) { return .failure(rejection) }
        if forced {
            if let rejection = self.beginManual(id, from: client) { return .failure(rejection) }
            guard self.hardware.forceMode(id) else {
                self.abandon(id)
                return .failure(.writeFailed)
            }
            self.acquire(client, state: .manual, at: now)
            return .success(())
        }
        // A request for automatic is honoured whoever asks, but only for fans this helper holds.
        if self.state == .curve {
            return self.releaseAll(reason: nil) ? .success(()) : .failure(.writeFailed)
        }
        guard self.held[id] != nil else { return .success(()) }
        let released = self.releaseOne(id)
        self.settleAfterRelease()
        return released ? .success(()) : .failure(.writeFailed)
    }

    public func setManualSpeed(_ id: Int, rpm: Int, from client: Client, at now: TimeInterval) -> Result<Void, Rejection> {
        if let rejection = self.admit(id: id) { return .failure(rejection) }
        guard rpm >= 0 else { return .failure(.writeFailed) }
        if let rejection = self.beginManual(id, from: client) { return .failure(rejection) }
        guard self.hardware.force(id, rpm: rpm) else {
            self.abandon(id)
            return .failure(.writeFailed)
        }
        self.held[id] = .some(self.writtenTarget(id, requested: rpm))
        self.acquire(client, state: .manual, at: now)
        return .success(())
    }

    public func armCurve(_ config: FanCurveConfig, sensors: [String], guardSensors: [String],
                         from client: Client, at now: TimeInterval) -> Result<Void, Rejection> {
        guard !self.sleeping else { return .failure(.sleeping) }
        guard self.pendingRelease.isEmpty else { return .failure(.releasePending) }
        if self.isLeased(toSomeoneOtherThan: client) { return .failure(.busy) }
        guard let engine = FanCurveEngine(config: config) else { return .failure(.invalidConfig) }
        let selected = Self.temperatureKeys(sensors)
        guard !selected.isEmpty, selected.count == sensors.count else { return .failure(.invalidSensors) }
        guard selected.contains(where: { self.plausible(self.hardware.temperature($0)) != nil }) else {
            return .failure(.unreadableSensor)
        }
        guard let count = self.hardware.fanCount(), count > 0 else { return .failure(.invalidFan) }
        for id in 0..<count {
            guard let range = self.hardware.fanRange(id),
                  FanCurveEngine.rpm(percent: 50, min: range.min, max: range.max) != nil else {
                return .failure(.unusableFanRange)
            }
        }

        // Fans held manually go back first; the curve decides from a clean state.
        if !self.releaseAll(reason: nil) { return .failure(.releasePending) }
        self.engine = engine
        self.sensors = selected
        self.guardSensors = Self.temperatureKeys(guardSensors).filter { !selected.contains($0) }
        self.lastTemperature = nil
        self.acquire(client, state: .curve, at: now)
        return .success(())
    }

    /// Keeps the lease alive. It never takes or re-takes control by itself.
    public func heartbeat(from client: Client, at now: TimeInterval) {
        guard self.state != .idle, self.owner == client else { return }
        self.lastRenewal = now
    }

    /// Hands back everything this helper holds. Always honoured.
    @discardableResult
    public func disarm() -> Bool {
        let released = self.releaseAll(reason: nil)
        self.fault = nil
        return released
    }

    /// The app's connection closed or broke.
    public func clientGone(_ client: Client) {
        guard self.owner == client else { return }
        self.releaseAll(reason: "the app disconnected")
    }

    // MARK: - system events

    public func willSleep() {
        self.sleeping = true
        self.releaseAll(reason: Self.sleepReason)
    }

    public func didWake() {
        self.sleeping = false
        self.retryPendingReleases()
    }

    /// Hands everything back. Returns false while a hand-back is still unconfirmed;
    /// calling it again retries.
    @discardableResult
    public func shutdown() -> Bool {
        self.releaseAll(reason: "the helper is stopping")
        self.retryPendingReleases()
        return self.pendingRelease.isEmpty
    }

    // MARK: - loop

    public func tick(at now: TimeInterval) {
        self.retryPendingReleases()
        guard self.state != .idle else { return }

        if now - self.lastRenewal > self.leaseDuration || now < self.lastRenewal {
            self.releaseAll(reason: Self.leaseReason)
            return
        }
        guard !self.sleeping else { return }
        let changed = self.fansChangedOutside()
        if !changed.isEmpty {
            // Every fan goes back to the system, the changed ones included. Forgetting a fan
            // that is still forced would leave it at a fixed speed with nobody watching it;
            // a real second controller simply sets its speed again.
            self.releaseAll(reason: "another program changed the fans", always: true)
            return
        }
        guard self.state == .curve, var engine = self.engine else { return }

        // Single sensors drop out for a tick on Apple silicon. The curve follows the hottest one
        // that reads sensibly and only faults when none of the selected sensors does.
        var hottest: Double? = self.sensors.compactMap { self.plausible(self.hardware.temperature($0)) }.max()
        // Sensors outside the selection can only raise the alarm, never fault the curve.
        if let selected = hottest {
            let guardMax = self.guardSensors.compactMap { self.plausible(self.hardware.temperature($0)) }.max()
            if let guardMax, guardMax >= engine.config.ceiling, guardMax > selected {
                hottest = guardMax
            }
        }
        self.lastTemperature = hottest

        let output = engine.step(temperature: hottest, at: now)
        self.engine = engine
        switch output {
        case .fault:
            self.releaseAll(reason: "a temperature sensor could not be read")
        case .automatic:
            if !self.held.isEmpty {
                for id in Array(self.held.keys).sorted() { _ = self.releaseOne(id) }
                self.persist()
            }
        case .percent(let percent):
            guard let count = self.hardware.fanCount(), count > 0 else {
                self.releaseAll(reason: "the fans could not be read")
                return
            }
            for id in 0..<count {
                guard let range = self.hardware.fanRange(id),
                      let rpm = FanCurveEngine.rpm(percent: percent, min: range.min, max: range.max) else {
                    self.releaseAll(reason: "a fan's speed range could not be read")
                    return
                }
                if self.held[id] == nil {
                    if let rejection = self.take(id) {
                        self.releaseAll(reason: rejection.rawValue, always: true)
                        return
                    }
                } else if !FanCurveEngine.shouldWrite(target: rpm, lastWritten: self.held[id] ?? nil) {
                    continue
                }
                guard self.hardware.force(id, rpm: rpm) else {
                    self.releaseAll(reason: "a fan did not accept the change")
                    return
                }
                self.held[id] = .some(self.writtenTarget(id, requested: rpm))
            }
        }
    }

    // MARK: - internals

    private func admit(id: Int) -> Rejection? {
        if self.sleeping { return .sleeping }
        guard id >= 0, let count = self.hardware.fanCount(), id < count else { return .invalidFan }
        if self.pendingRelease.contains(id) { return .releasePending }
        return nil
    }

    private func isLeased(toSomeoneOtherThan client: Client) -> Bool {
        guard self.state != .idle, let owner = self.owner else { return false }
        return owner != client
    }

    /// Everything that must be true before a manual command may write to a fan.
    private func beginManual(_ id: Int, from client: Client) -> Rejection? {
        if self.isLeased(toSomeoneOtherThan: client) { return .busy }
        // Leaving curve mode gives back every fan the curve held, so none is left at a stale speed.
        if self.state == .curve && !self.releaseAll(reason: nil) { return .releasePending }
        return self.take(id)
    }

    /// Makes this helper responsible for a fan before anything is written to it, so a write
    /// that fails halfway still leaves a fan that will be handed back.
    private func take(_ id: Int) -> Rejection? {
        if self.held[id] != nil { return nil }
        if self.hardware.fanMode(id) == 1 { return .heldByAnother }
        self.held[id] = .some(nil)
        if !self.persist() {
            self.held.removeValue(forKey: id)
            return .persistFailed
        }
        return nil
    }

    /// A write to a fan this helper had taken failed: hand it back and drop an empty lease.
    private func abandon(_ id: Int) {
        _ = self.releaseOne(id)
        self.settleAfterRelease()
    }

    private func acquire(_ client: Client, state: FanControlStatus.State, at now: TimeInterval) {
        self.owner = client
        self.state = state
        self.lastRenewal = now
        self.fault = nil
    }

    private func leaveCurve() {
        self.engine = nil
        self.sensors = []
        self.guardSensors = []
        self.lastTemperature = nil
    }

    /// The target as the fan reports it after a write. The driver may clamp or round what was
    /// asked for, and the outside-change check must compare against what is really there.
    private func writtenTarget(_ id: Int, requested: Int) -> Int {
        self.outsideStrikes[id] = 0
        // The firmware can still report the previous target right after a write, so a read-back
        // here is not trusted. The driver clamps into the fan's range; do the same.
        guard requested > 0, let range = self.hardware.fanRange(id), range.max >= range.min else { return requested }
        return Int(min(max(Double(requested), range.min), range.max).rounded())
    }

    private func releaseOne(_ id: Int) -> Bool {
        self.held.removeValue(forKey: id)
        if self.hardware.release(id) {
            self.pendingRelease.remove(id)
            return true
        }
        self.pendingRelease.insert(id)
        return false
    }

    /// Drops the lease first, then hands back every fan this helper holds.
    @discardableResult
    private func releaseAll(reason: String?, always: Bool = false) -> Bool {
        let wasActive = always || self.state != .idle || !self.held.isEmpty
        self.state = .idle
        self.owner = nil
        self.leaveCurve()
        for id in Array(self.held.keys).sorted() {
            _ = self.releaseOne(id)
        }
        if let reason, wasActive {
            self.fault = reason
            self.log("fans handed back: \(reason)")
        }
        self.persist()
        return self.pendingRelease.isEmpty
    }

    private func settleAfterRelease() {
        if self.held.isEmpty && self.state == .manual {
            self.state = .idle
            self.owner = nil
        }
        self.persist()
    }

    private func retryPendingReleases() {
        guard !self.pendingRelease.isEmpty else { return }
        for id in self.pendingRelease.sorted() where self.hardware.release(id) {
            self.pendingRelease.remove(id)
        }
        self.persist()
    }

    /// Fans we forced that are no longer forced, or no longer at the target we wrote:
    /// something else is controlling them, and we step aside instead of fighting.
    /// The firmware reports a target a few RPM away from the one written (2554 for 2550 on an
    /// M5 MacBook Pro), so only a clearly different target counts as someone else's.
    private static let targetTolerance: Double = 150

    /// A fan must look changed on this many ticks in a row. Mode and target take a moment to
    /// follow a write, and a single stale reading is not another program.
    private static let outsideStrikeLimit = 3
    private var outsideStrikes: [Int: Int] = [:]

    private func fansChangedOutside() -> [Int] {
        var changed: [Int] = []
        for (id, target) in self.held {
            guard let mode = self.hardware.fanMode(id) else { continue }
            var differs = false
            if mode != 1 {
                differs = true
            } else if let target, let current = self.hardware.fanTarget(id), abs(current - Double(target)) > Self.targetTolerance {
                differs = true
            }
            if differs {
                self.outsideStrikes[id, default: 0] += 1
                if self.outsideStrikes[id, default: 0] >= Self.outsideStrikeLimit { changed.append(id) }
            } else {
                self.outsideStrikes[id] = 0
            }
        }
        if !changed.isEmpty { self.outsideStrikes = [:] }
        return changed.sorted()
    }

    /// Writes the set of fans this helper is responsible for, when it has changed.
    @discardableResult
    private func persist() -> Bool {
        let ids = Set(self.held.keys).union(self.pendingRelease).sorted()
        guard ids != self.lastPersisted else { return true }
        guard self.persistHolding?(ids) ?? true else { return false }
        self.lastPersisted = ids
        return true
    }

    private func plausible(_ value: Double?) -> Double? {
        guard let value, value.isFinite, FanCurveConfig.plausibleRange.contains(value) else { return nil }
        return value
    }

    /// SMC temperature keys only: four printable ASCII characters starting with "T".
    static func temperatureKeys(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { key in
            let scalars = Array(key.unicodeScalars)
            guard scalars.count == 4, scalars[0] == "T",
                  scalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 && $0.value < 0x7f }) else { return false }
            return seen.insert(key).inserted
        }.prefix(32).map { $0 }
    }
}
