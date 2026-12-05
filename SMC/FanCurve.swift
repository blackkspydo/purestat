//
//  FanCurve.swift
//  SMC
//
//  Temperature-based fan curve. Pure logic: no SMC, no timers, no I/O.
//  The caller feeds one temperature reading per tick and applies the result.
//

import Foundation

public struct FanCurvePoint: Codable, Equatable {
    /// Degrees Celsius.
    public var temperature: Double
    /// 0...100, share of the fan's min...max RPM range.
    public var percent: Double

    public init(temperature: Double, percent: Double) {
        self.temperature = temperature
        self.percent = percent
    }
}

public struct FanCurveConfig: Codable, Equatable {
    /// Sorted by temperature. The first point is where the curve takes the fans over.
    public var points: [FanCurvePoint]
    /// Share of each new reading in the smoothed temperature (1 disables smoothing).
    public var smoothing: Double
    /// Consecutive readings at or above the first point needed before taking over.
    public var engageSamples: Int
    /// Fans go back to the system once the temperature is this far below the first point...
    public var releaseDelta: Double
    /// ...and has stayed there for this many seconds.
    public var releaseHold: TimeInterval
    /// Speed only drops once the temperature is this far below the level that set it...
    public var downDelta: Double
    /// ...and has stayed there for this many seconds.
    public var downHold: TimeInterval
    /// A single raw reading at or above this forces full speed immediately.
    public var ceiling: Double

    public init(
        points: [FanCurvePoint],
        smoothing: Double = 0.4,
        engageSamples: Int = 3,
        releaseDelta: Double = 8,
        releaseHold: TimeInterval = 30,
        downDelta: Double = 3,
        downHold: TimeInterval = 15,
        ceiling: Double = 105
    ) {
        self.points = points
        self.smoothing = smoothing
        self.engageSamples = engageSamples
        self.releaseDelta = releaseDelta
        self.releaseHold = releaseHold
        self.downDelta = downDelta
        self.downHold = downHold
        self.ceiling = ceiling
    }

    public static let standard = FanCurveConfig(points: [
        FanCurvePoint(temperature: 65, percent: 30),
        FanCurvePoint(temperature: 80, percent: 60),
        FanCurvePoint(temperature: 90, percent: 100)
    ])

    /// Readings outside this range are treated as a sensor fault, not as a temperature.
    public static let plausibleRange: ClosedRange<Double> = 10...130

    public var isValid: Bool {
        guard !self.points.isEmpty, self.points.count <= 16 else { return false }
        for (i, p) in self.points.enumerated() {
            guard p.temperature.isFinite, p.percent.isFinite else { return false }
            guard (30...110).contains(p.temperature), (0...100).contains(p.percent) else { return false }
            if i > 0 {
                let prev = self.points[i-1]
                guard p.temperature > prev.temperature, p.percent >= prev.percent else { return false }
            }
        }
        guard let first = self.points.first, let last = self.points.last else { return false }
        guard self.smoothing.isFinite, self.smoothing > 0, self.smoothing <= 1 else { return false }
        guard (1...30).contains(self.engageSamples) else { return false }
        guard self.releaseDelta.isFinite, self.releaseDelta >= 1, first.temperature - self.releaseDelta >= 20 else { return false }
        guard self.releaseHold.isFinite, (0...600).contains(self.releaseHold) else { return false }
        guard self.downDelta.isFinite, (0...30).contains(self.downDelta) else { return false }
        guard self.downHold.isFinite, (0...600).contains(self.downHold) else { return false }
        guard self.ceiling.isFinite, self.ceiling > last.temperature, self.ceiling <= 115 else { return false }
        return true
    }

    /// Curve value for a temperature, clamped to the first and last points.
    public func percent(at temperature: Double) -> Double {
        guard let first = self.points.first, let last = self.points.last else { return 100 }
        if temperature <= first.temperature { return first.percent }
        if temperature >= last.temperature { return last.percent }
        for i in 1..<self.points.count where temperature <= self.points[i].temperature {
            let a = self.points[i-1]
            let b = self.points[i]
            let t = (temperature - a.temperature) / (b.temperature - a.temperature)
            return a.percent + (b.percent - a.percent) * t
        }
        return last.percent
    }
}

public enum FanCurveOutput: Equatable {
    /// Leave the fans to the system.
    case automatic
    /// Force the fans to this share (0...100) of their min...max range.
    case percent(Double)
    /// The reading cannot be trusted. Hand the fans back and stop until re-armed.
    case fault
}

public struct FanCurveEngine {
    public let config: FanCurveConfig

    public private(set) var controlling: Bool = false
    public private(set) var faulted: Bool = false
    public private(set) var smoothed: Double?

    private var current: Double = 0
    private var referenceTemperature: Double = 0
    private var engageCount: Int = 0
    private var lowerSince: TimeInterval?
    private var releaseSince: TimeInterval?

    /// Returns nil for a config that fails validation.
    public init?(config: FanCurveConfig) {
        guard config.isValid else { return nil }
        self.config = config
    }

    /// One tick. `temperature` is the hottest selected sensor, nil when it could not be read.
    /// `now` is a monotonic clock in seconds.
    public mutating func step(temperature: Double?, at now: TimeInterval) -> FanCurveOutput {
        if self.faulted { return .fault }
        guard let raw = temperature, raw.isFinite, FanCurveConfig.plausibleRange.contains(raw), now.isFinite else {
            self.faulted = true
            self.controlling = false
            return .fault
        }

        let smoothed = self.smoothed.map { $0 + (raw - $0) * self.config.smoothing } ?? raw
        self.smoothed = smoothed

        // A dangerous reading acts at once, on the raw value, whatever the smoothing says.
        if raw >= self.config.ceiling {
            self.controlling = true
            self.current = 100
            self.referenceTemperature = max(smoothed, self.config.points.last?.temperature ?? smoothed)
            self.lowerSince = nil
            self.releaseSince = nil
            return .percent(100)
        }

        guard let takeover = self.config.points.first?.temperature else {
            self.faulted = true
            return .fault
        }

        if !self.controlling {
            // Short spikes must not start the fans: require several readings in a row.
            self.engageCount = raw >= takeover ? self.engageCount + 1 : 0
            guard self.engageCount >= self.config.engageSamples else { return .automatic }
            self.controlling = true
            self.engageCount = 0
            self.current = self.config.percent(at: smoothed)
            self.referenceTemperature = smoothed
            self.lowerSince = nil
            self.releaseSince = nil
            return .percent(self.current)
        }

        if smoothed < takeover - self.config.releaseDelta {
            let since = self.releaseSince ?? now
            self.releaseSince = since
            if now - since >= self.config.releaseHold {
                self.controlling = false
                self.current = 0
                self.lowerSince = nil
                self.releaseSince = nil
                return .automatic
            }
        } else {
            self.releaseSince = nil
        }

        let wanted = self.config.percent(at: smoothed)
        if wanted >= self.current {
            self.current = wanted
            self.referenceTemperature = smoothed
            self.lowerSince = nil
        } else if smoothed <= self.referenceTemperature - self.config.downDelta {
            let since = self.lowerSince ?? now
            self.lowerSince = since
            if now - since >= self.config.downHold {
                self.current = wanted
                self.referenceTemperature = smoothed
                self.lowerSince = nil
            }
        } else {
            self.lowerSince = nil
        }

        return .percent(self.current)
    }

    /// Clears a fault and all history, as when the app re-arms after wake.
    public mutating func reset() {
        self.controlling = false
        self.faulted = false
        self.smoothed = nil
        self.current = 0
        self.referenceTemperature = 0
        self.engageCount = 0
        self.lowerSince = nil
        self.releaseSince = nil
    }

    /// Converts a curve percentage to a target RPM inside the fan's own range.
    /// Returns nil when the range is unusable, in which case the fan must not be forced.
    public static func rpm(percent: Double, min: Double, max: Double) -> Int? {
        guard percent.isFinite, min.isFinite, max.isFinite, min > 0, max > min, max < 20000 else { return nil }
        let share = Swift.min(Swift.max(percent, 0), 100) / 100
        return Int((min + (max - min) * share).rounded())
    }

    /// True when a new target differs enough from the last written one to be worth a write.
    public static func shouldWrite(target: Int, lastWritten: Int?, step: Int = 100) -> Bool {
        guard let lastWritten else { return true }
        return abs(target - lastWritten) >= step
    }
}
