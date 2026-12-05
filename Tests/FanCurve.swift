import XCTest

// Run with: python3 Kit/scripts/run-smc-tests.py
final class FanCurveTests: XCTestCase {
    // No smoothing and no delays unless a test asks for them, so each rule is tested alone.
    private func config(
        smoothing: Double = 1, engage: Int = 1, releaseDelta: Double = 8, releaseHold: TimeInterval = 0,
        downDelta: Double = 0, downHold: TimeInterval = 0
    ) -> FanCurveConfig {
        FanCurveConfig(points: FanCurveConfig.standard.points, smoothing: smoothing, engageSamples: engage,
                       releaseDelta: releaseDelta, releaseHold: releaseHold, downDelta: downDelta, downHold: downHold)
    }
    private func engine(_ config: FanCurveConfig) -> FanCurveEngine {
        FanCurveEngine(config: config)!
    }
    private func percent(_ output: FanCurveOutput, file: StaticString = #filePath, line: UInt = #line) -> Double {
        if case .percent(let value) = output { return value }
        XCTFail("expected a percentage, got \(output)", file: file, line: line)
        return -1
    }

    func testStandardConfigIsValid() {
        XCTAssertTrue(FanCurveConfig.standard.isValid)
        XCTAssertNotNil(FanCurveEngine(config: .standard))
    }
    func testInvalidConfigsAreRejected() {
        var c = FanCurveConfig.standard
        c.points = []
        XCTAssertNil(FanCurveEngine(config: c))
        c = .standard
        c.points[1].temperature = 60 // not increasing
        XCTAssertFalse(c.isValid)
        c = .standard
        c.points[2].percent = 40 // speed falls as temperature rises
        XCTAssertFalse(c.isValid)
        c = .standard
        c.points[0].percent = 120
        XCTAssertFalse(c.isValid)
        c = .standard
        c.points[0].temperature = .nan
        XCTAssertFalse(c.isValid)
        c = .standard
        c.ceiling = 85 // below the last point
        XCTAssertFalse(c.isValid)
        c = .standard
        c.smoothing = 0
        XCTAssertFalse(c.isValid)
        c = .standard
        c.engageSamples = 0
        XCTAssertFalse(c.isValid)
        c = .standard
        c.releaseDelta = 60 // would hand back below 20 C
        XCTAssertFalse(c.isValid)
    }
    func testInterpolation() {
        let c = FanCurveConfig.standard
        XCTAssertEqual(c.percent(at: 40), 30)
        XCTAssertEqual(c.percent(at: 65), 30)
        XCTAssertEqual(c.percent(at: 72.5), 45, accuracy: 0.001)
        XCTAssertEqual(c.percent(at: 80), 60)
        XCTAssertEqual(c.percent(at: 85), 80, accuracy: 0.001)
        XCTAssertEqual(c.percent(at: 90), 100)
        XCTAssertEqual(c.percent(at: 120), 100)
    }
    func testStaysAutomaticBelowFirstPoint() {
        var e = self.engine(self.config())
        for t in 0..<20 {
            XCTAssertEqual(e.step(temperature: 55, at: Double(t)), .automatic)
        }
        XCTAssertFalse(e.controlling)
    }
    func testShortSpikeDoesNotTakeOver() {
        var e = self.engine(self.config(engage: 3))
        XCTAssertEqual(e.step(temperature: 50, at: 0), .automatic)
        XCTAssertEqual(e.step(temperature: 95, at: 2), .automatic)
        XCTAssertEqual(e.step(temperature: 96, at: 4), .automatic)
        XCTAssertEqual(e.step(temperature: 50, at: 6), .automatic)
        XCTAssertEqual(e.step(temperature: 95, at: 8), .automatic)
        XCTAssertFalse(e.controlling)
    }
    func testSustainedHeatTakesOver() {
        var e = self.engine(self.config(engage: 3))
        XCTAssertEqual(e.step(temperature: 80, at: 0), .automatic)
        XCTAssertEqual(e.step(temperature: 80, at: 2), .automatic)
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 4)), 60)
        XCTAssertTrue(e.controlling)
    }
    func testRampsUpImmediately() {
        var e = self.engine(self.config(downDelta: 3, downHold: 15))
        XCTAssertEqual(self.percent(e.step(temperature: 65, at: 0)), 30)
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 2)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 90, at: 4)), 100)
    }
    func testRampsDownOnlyAfterDropAndHold() {
        var e = self.engine(self.config(downDelta: 3, downHold: 15))
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 0)), 60)
        // 2 C lower is inside the dead band: no change however long it lasts.
        XCTAssertEqual(self.percent(e.step(temperature: 78, at: 2)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 78, at: 100)), 60)
        // 5 C lower starts the hold; speed stays until it has run out.
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 102)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 116)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 117)), 50, accuracy: 0.001)
    }
    func testReboundRestartsTheHold() {
        var e = self.engine(self.config(downDelta: 3, downHold: 15))
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 0)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 2)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 79, at: 10)), 60) // rebound
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 12)), 60)
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 20)), 60) // 18 s since the first drop, 8 s since the rebound
        XCTAssertEqual(self.percent(e.step(temperature: 75, at: 27)), 50, accuracy: 0.001)
    }
    func testHandsBackOnlyBelowReleaseTemperatureAfterHold() {
        var e = self.engine(self.config(releaseDelta: 8, releaseHold: 30))
        XCTAssertEqual(self.percent(e.step(temperature: 70, at: 0)), 40, accuracy: 0.001)
        // Between the release (57) and takeover (65) temperatures the fans stay forced at the first point.
        XCTAssertEqual(self.percent(e.step(temperature: 60, at: 2)), 30)
        XCTAssertEqual(self.percent(e.step(temperature: 60, at: 500)), 30)
        XCTAssertEqual(self.percent(e.step(temperature: 55, at: 502)), 30)
        XCTAssertEqual(self.percent(e.step(temperature: 55, at: 531)), 30)
        XCTAssertEqual(e.step(temperature: 55, at: 532), .automatic)
        XCTAssertFalse(e.controlling)
    }
    func testReleaseHoldRestartsWhenTemperatureComesBack() {
        var e = self.engine(self.config(releaseDelta: 8, releaseHold: 30))
        _ = e.step(temperature: 70, at: 0)
        _ = e.step(temperature: 55, at: 2)
        _ = e.step(temperature: 60, at: 20)
        XCTAssertEqual(self.percent(e.step(temperature: 55, at: 40)), 30)
        XCTAssertEqual(self.percent(e.step(temperature: 55, at: 69)), 30)
        XCTAssertEqual(e.step(temperature: 55, at: 70), .automatic)
    }
    func testNoModeFlappingAroundTakeover() {
        var e = self.engine(self.config(engage: 3, releaseDelta: 8, releaseHold: 30))
        var changes = 0
        var wasControlling = false
        // Temperature wobbles +-2 C around the takeover point for ten minutes.
        for i in 0..<300 {
            _ = e.step(temperature: i % 2 == 0 ? 67 : 63, at: Double(i * 2))
            if e.controlling != wasControlling { changes += 1 }
            wasControlling = e.controlling
        }
        XCTAssertLessThanOrEqual(changes, 1)
    }
    func testCeilingForcesFullSpeedAtOnce() {
        var e = self.engine(self.config(smoothing: 0.2, engage: 5, downDelta: 3, downHold: 15))
        XCTAssertEqual(e.step(temperature: 50, at: 0), .automatic)
        XCTAssertEqual(self.percent(e.step(temperature: 106, at: 2)), 100)
        XCTAssertTrue(e.controlling)
        // It does not drop straight back when the next reading is cooler; the usual hold applies.
        XCTAssertEqual(self.percent(e.step(temperature: 70, at: 4)), 100)
        XCTAssertEqual(self.percent(e.step(temperature: 70, at: 18)), 100)
        XCTAssertLessThan(self.percent(e.step(temperature: 70, at: 20)), 100)
    }
    func testSmoothingDampsASingleReading() {
        var e = self.engine(self.config(smoothing: 0.4))
        _ = e.step(temperature: 70, at: 0)
        _ = e.step(temperature: 90, at: 2)
        XCTAssertEqual(e.smoothed!, 78, accuracy: 0.001)
    }
    func testMissingReadingFaultsAndLatches() {
        var e = self.engine(self.config())
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 0)), 60)
        XCTAssertEqual(e.step(temperature: nil, at: 2), .fault)
        XCTAssertEqual(e.step(temperature: 80, at: 4), .fault)
        XCTAssertTrue(e.faulted)
        XCTAssertFalse(e.controlling)
        e.reset()
        XCTAssertEqual(self.percent(e.step(temperature: 80, at: 6)), 60)
    }
    func testImplausibleReadingsFault() {
        for bad in [Double.nan, .infinity, -5, 0, 9.9, 131, 500] {
            var e = self.engine(self.config())
            XCTAssertEqual(e.step(temperature: bad, at: 0), .fault, "\(bad)")
        }
    }
    func testOutputNeverLeavesRange() {
        var e = self.engine(.standard)
        var seed: UInt64 = 42
        for i in 0..<5000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let t = 20 + Double(seed >> 40).truncatingRemainder(dividingBy: 100)
            if case .percent(let p) = e.step(temperature: t, at: Double(i) * 2) {
                XCTAssertTrue((30...100).contains(p), "\(p) at \(t)")
            }
        }
    }
    func testRPMConversion() {
        XCTAssertEqual(FanCurveEngine.rpm(percent: 0, min: 1350, max: 5349), 1350)
        XCTAssertEqual(FanCurveEngine.rpm(percent: 100, min: 1350, max: 5349), 5349)
        XCTAssertEqual(FanCurveEngine.rpm(percent: 50, min: 1350, max: 5777), 3564)
        XCTAssertEqual(FanCurveEngine.rpm(percent: 250, min: 1350, max: 5349), 5349)
        XCTAssertEqual(FanCurveEngine.rpm(percent: -10, min: 1350, max: 5349), 1350)
        XCTAssertNil(FanCurveEngine.rpm(percent: 50, min: 0, max: 5349))
        XCTAssertNil(FanCurveEngine.rpm(percent: 50, min: 5000, max: 5000))
        XCTAssertNil(FanCurveEngine.rpm(percent: .nan, min: 1350, max: 5349))
        XCTAssertNil(FanCurveEngine.rpm(percent: 50, min: 1350, max: .infinity))
    }
    func testWriteThreshold() {
        XCTAssertTrue(FanCurveEngine.shouldWrite(target: 2000, lastWritten: nil))
        XCTAssertFalse(FanCurveEngine.shouldWrite(target: 2050, lastWritten: 2000))
        XCTAssertTrue(FanCurveEngine.shouldWrite(target: 2100, lastWritten: 2000))
        XCTAssertTrue(FanCurveEngine.shouldWrite(target: 1900, lastWritten: 2000))
    }
    func testConfigRoundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(FanCurveConfig.standard)
        XCTAssertEqual(try JSONDecoder().decode(FanCurveConfig.self, from: data), .standard)
    }
}
