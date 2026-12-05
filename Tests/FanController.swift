import XCTest

// Run with: python3 Kit/scripts/run-smc-tests.py
final class FakeFanHardware: FanHardware {
    var count: Int? = 2
    var ranges: [Int: (min: Double, max: Double)] = [0: (1350, 5349), 1: (1350, 5777)]
    var temperatures: [String: Double] = ["Tp01": 50, "Tp05": 50, "Tg0f": 45]
    var modes: [Int: Int] = [0: 0, 1: 0]
    var targets: [Int: Double] = [0: 0, 1: 0]
    var failForce: Set<Int> = []
    /// The mode write lands but the target write fails, as can happen on real hardware.
    var failForceAfterMode: Set<Int> = []
    var clampToMinimum = false
    var failRelease: Set<Int> = []
    var log: [String] = []

    func fanCount() -> Int? { self.count }
    func fanRange(_ id: Int) -> (min: Double, max: Double)? { self.ranges[id] }
    func temperature(_ key: String) -> Double? { self.temperatures[key] }
    func fanMode(_ id: Int) -> Int? { self.modes[id] }
    func fanTarget(_ id: Int) -> Double? { self.targets[id] }
    func force(_ id: Int, rpm: Int) -> Bool {
        guard !self.failForce.contains(id) else { return false }
        self.modes[id] = 1
        guard !self.failForceAfterMode.contains(id) else { return false }
        var value = Double(rpm)
        if self.clampToMinimum, rpm > 0, let range = self.ranges[id] { value = max(value, range.min) }
        self.targets[id] = value
        self.log.append("force \(id) \(rpm)")
        return true
    }
    func forceMode(_ id: Int) -> Bool {
        guard !self.failForce.contains(id) else { return false }
        self.modes[id] = 1
        self.log.append("mode \(id)")
        return true
    }
    func release(_ id: Int) -> Bool {
        guard !self.failRelease.contains(id) else { return false }
        self.modes[id] = 0
        self.targets[id] = 0
        self.log.append("release \(id)")
        return true
    }
    var allAutomatic: Bool { self.modes.values.allSatisfy { $0 == 0 } }
}

final class FanControllerTests: XCTestCase {
    private var hw: FakeFanHardware!
    private var c: FanController!
    private var persisted: [[Int]] = []
    private var persistWorks = true
    private let app: FanController.Client = "app"

    override func setUp() {
        super.setUp()
        self.hw = FakeFanHardware()
        self.c = FanController(hardware: self.hw, leaseDuration: 10)
        self.persisted = []
        self.persistWorks = true
        self.c.persistHolding = { [unowned self] ids in
            guard self.persistWorks else { return false }
            self.persisted.append(ids)
            return true
        }
    }

    // Takes over on the first hot reading, with no smoothing or delays.
    private var quick: FanCurveConfig {
        FanCurveConfig(points: FanCurveConfig.standard.points, smoothing: 1, engageSamples: 1,
                       releaseDelta: 8, releaseHold: 0, downDelta: 0, downHold: 0)
    }
    private func arm(_ config: FanCurveConfig? = nil, sensors: [String] = ["Tp01", "Tp05"], guards: [String] = [],
                     at now: TimeInterval = 0) -> Result<Void, FanController.Rejection> {
        self.c.armCurve(config ?? self.quick, sensors: sensors, guardSensors: guards, from: self.app, at: now)
    }
    private func heat(_ value: Double) {
        self.hw.temperatures["Tp01"] = value
    }
    private func assertSuccess(_ result: Result<Void, FanController.Rejection>, file: StaticString = #filePath, line: UInt = #line) {
        if case .failure(let rejection) = result { XCTFail("rejected: \(rejection)", file: file, line: line) }
    }
    private func assertRejected(_ result: Result<Void, FanController.Rejection>, _ expected: FanController.Rejection,
                                file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let rejection) = result else { return XCTFail("expected \(expected)", file: file, line: line) }
        XCTAssertEqual(rejection, expected, file: file, line: line)
    }

    // MARK: - curve

    func testArmedCurveLeavesCoolFansAlone() {
        self.assertSuccess(self.arm())
        self.c.tick(at: 2)
        XCTAssertTrue(self.hw.log.isEmpty)
        XCTAssertEqual(self.c.status.state, .curve)
        XCTAssertFalse(self.c.isIdle)
        XCTAssertTrue(self.persisted.isEmpty)
    }
    func testCurveForcesEachFanInsideItsOwnRange() {
        self.assertSuccess(self.arm())
        self.heat(80) // 60 %
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.targets[0], 3749)
        XCTAssertEqual(self.hw.targets[1], 4006)
        XCTAssertEqual(self.c.status.targets, [0: 3749, 1: 4006])
        XCTAssertEqual(self.persisted, [[0], [0, 1]])
    }
    func testCurveUsesHottestSelectedSensor() {
        self.assertSuccess(self.arm())
        self.hw.temperatures["Tp05"] = 90
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.targets[0], 5349)
        XCTAssertEqual(self.c.status.temperature, 90)
    }
    func testSmallChangesAreNotRewritten() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.log = []
        self.heat(80.5) // about 53 RPM more on fan 0, 59 on fan 1
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.log.isEmpty)
    }
    func testCurveHandsBackWhenCool() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.heat(50)
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .curve) // still armed, just not holding
        XCTAssertEqual(self.persisted.last, [])
    }
    func testOneUnreadableSensorIsIgnored() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        // One sensor dropping out, or reading nonsense, leaves the curve on the other.
        self.hw.temperatures["Tp05"] = nil
        self.c.tick(at: 4)
        self.hw.temperatures["Tp05"] = 0
        self.c.tick(at: 6)
        XCTAssertEqual(self.c.status.state, .curve)
        XCTAssertNil(self.c.status.fault)
        XCTAssertEqual(self.hw.modes[0], 1)
        XCTAssertEqual(self.c.status.temperature, 80)
    }
    func testAllSensorsUnreadableHandsBackAndLatches() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.temperatures["Tp01"] = nil
        self.hw.temperatures["Tp05"] = nil
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertNotNil(self.c.status.fault)
        // It stays handed back even when the sensors return.
        self.hw.temperatures["Tp01"] = 85
        self.hw.temperatures["Tp05"] = 85
        self.c.heartbeat(from: self.app, at: 5)
        self.c.tick(at: 6)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testAllReadingsImplausibleHandsBack() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.temperatures["Tp01"] = 400
        self.hw.temperatures["Tp05"] = 400
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertNotNil(self.c.status.fault)
    }
    func testGuardSensorAtCeilingForcesFullSpeed() {
        self.assertSuccess(self.arm(guards: ["Tg0f"]))
        self.hw.temperatures["Tg0f"] = 106
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.targets[0], 5349)
        XCTAssertEqual(self.hw.targets[1], 5777)
    }
    func testGuardSensorBelowCeilingIsIgnored() {
        self.assertSuccess(self.arm(guards: ["Tg0f"]))
        self.hw.temperatures["Tg0f"] = 95
        self.c.tick(at: 2)
        XCTAssertTrue(self.hw.log.isEmpty)
    }
    func testUnreadableGuardSensorDoesNotFault() {
        self.assertSuccess(self.arm(guards: ["Tg0f"]))
        self.hw.temperatures["Tg0f"] = nil
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.targets[0], 3749)
        XCTAssertNil(self.c.status.fault)
    }
    func testFailedWriteHandsEverythingBack() {
        self.assertSuccess(self.arm())
        self.hw.failForce = [1]
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertNotNil(self.c.status.fault)
    }
    func testUnreadableFanRangeDuringCurveHandsBack() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.ranges[1] = nil
        self.heat(90)
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
    }

    // MARK: - arming

    func testArmRejectsBadInput() {
        var bad = self.quick
        bad.points = []
        self.assertRejected(self.arm(bad), .invalidConfig)
        self.assertRejected(self.arm(sensors: []), .invalidSensors)
        self.assertRejected(self.arm(sensors: ["Tp01", "F0Tg"]), .invalidSensors)
        self.assertRejected(self.arm(sensors: ["Tp01", "toolong"]), .invalidSensors)
        self.assertSuccess(self.arm(sensors: ["Tp01", "Txxx"])) // one readable sensor is enough
        self.c.disarm()
        self.assertRejected(self.arm(sensors: ["Txxx", "Tyyy"]), .unreadableSensor)
        self.hw.ranges[1] = (0, 0)
        self.assertRejected(self.arm(), .unusableFanRange)
        self.hw.ranges[1] = (1350, 5777)
        self.hw.count = nil
        self.assertRejected(self.arm(), .invalidFan)
        XCTAssertTrue(self.c.isIdle)
        XCTAssertTrue(self.hw.log.isEmpty)
    }
    func testArmReplacesManualControl() {
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0))
        self.assertSuccess(self.arm(at: 1))
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .curve)
    }

    // MARK: - lease

    func testLeaseExpiryHandsBack() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.tick(at: 10)
        XCTAssertFalse(self.hw.allAutomatic)
        self.c.tick(at: 10.5)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertTrue(self.c.isIdle)
    }
    func testHeartbeatKeepsLease() {
        self.assertSuccess(self.arm())
        self.heat(80)
        for t in stride(from: 2.0, through: 120, by: 2) {
            self.c.heartbeat(from: self.app, at: t)
            self.c.tick(at: t)
        }
        XCTAssertFalse(self.hw.allAutomatic)
    }
    func testHeartbeatFromAnotherClientDoesNotRenew() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.heartbeat(from: "someone else", at: 9)
        self.c.tick(at: 11)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testHeartbeatNeverRetakesControl() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.tick(at: 20) // expired
        self.hw.log = []
        self.c.heartbeat(from: self.app, at: 21)
        self.c.tick(at: 22)
        XCTAssertTrue(self.hw.log.isEmpty)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testManualControlAlsoExpires() {
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0))
        self.c.tick(at: 11)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testClientGoneHandsBackAtOnce() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.clientGone("someone else")
        XCTAssertFalse(self.hw.allAutomatic)
        self.c.clientGone(self.app)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.isIdle)
    }
    func testClockGoingBackwardsHandsBack() {
        self.assertSuccess(self.arm(at: 100))
        self.heat(80)
        self.c.tick(at: 102)
        self.c.tick(at: 50)
        XCTAssertTrue(self.hw.allAutomatic)
    }

    // MARK: - sleep

    func testSleepHandsBackAndBlocksCommands() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.willSleep()
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.status.sleeping)
        // Writes that were already on their way must not re-force a fan.
        self.assertRejected(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 3), .sleeping)
        self.assertRejected(self.c.setManualMode(0, forced: true, from: self.app, at: 3), .sleeping)
        self.assertRejected(self.arm(at: 3), .sleeping)
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testWakeStaysAutomaticUntilReArmed() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.c.willSleep()
        self.c.didWake()
        self.c.heartbeat(from: self.app, at: 100)
        self.c.tick(at: 100)
        self.c.tick(at: 102)
        XCTAssertTrue(self.hw.allAutomatic)
        self.assertSuccess(self.arm(at: 104))
        self.c.tick(at: 106)
        XCTAssertFalse(self.hw.allAutomatic)
    }
    func testFailedReleaseOnSleepIsRetriedOnWake() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.failRelease = [1]
        self.c.willSleep()
        XCTAssertEqual(self.hw.modes[0], 0)
        XCTAssertEqual(self.hw.modes[1], 1)
        XCTAssertTrue(self.c.status.releasePending)
        XCTAssertFalse(self.c.isIdle)
        self.hw.failRelease = []
        self.c.didWake()
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.isIdle)
    }

    // MARK: - release failures

    func testFailedReleaseIsRetriedEveryTick() {
        self.assertSuccess(self.c.setManualSpeed(1, rpm: 3000, from: self.app, at: 0))
        self.hw.failRelease = [1]
        XCTAssertFalse(self.c.disarm())
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.modes[1], 1)
        self.assertRejected(self.c.setManualSpeed(1, rpm: 4000, from: self.app, at: 2), .releasePending)
        self.assertRejected(self.arm(at: 2), .releasePending)
        self.hw.failRelease = []
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.persisted, [[1], []])
    }
    func testOneFailedReleaseStillReleasesTheOther() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.failRelease = [0]
        self.c.clientGone(self.app)
        XCTAssertEqual(self.hw.modes[1], 0)
        XCTAssertEqual(self.hw.modes[0], 1)
    }

    // MARK: - other controllers

    func testYieldsWhenAnotherProgramChangesMode() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.modes[0] = 0 // someone else put fan 0 back to automatic
        self.hw.log = []
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        // One odd reading is not enough; it has to stay that way.
        XCTAssertEqual(self.c.status.state, .curve)
        self.c.tick(at: 6)
        self.c.heartbeat(from: self.app, at: 7)
        self.c.tick(at: 8)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertNotNil(self.c.status.fault)
        XCTAssertFalse(self.hw.log.contains { $0.hasPrefix("force") })
        XCTAssertEqual(self.hw.log, ["release 0", "release 1"])
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testYieldsWhenAnotherProgramChangesTarget() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.hw.targets[1] = 2500
        self.hw.log = []
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        self.c.tick(at: 6)
        self.c.heartbeat(from: self.app, at: 7)
        self.c.tick(at: 8)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertNotNil(self.c.status.fault)
        // Both fans go back to the system; none is left forced with nobody watching it.
        XCTAssertEqual(self.hw.log, ["release 0", "release 1"])
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.isIdle)
    }
    func testFirmwareTargetDriftIsNotAnotherProgram() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        // The firmware settles a few RPM away from the written target.
        self.hw.targets[0] = (self.hw.targets[0] ?? 0) + 4
        self.hw.targets[1] = (self.hw.targets[1] ?? 0) - 5
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        XCTAssertEqual(self.c.status.state, .curve)
        XCTAssertNil(self.c.status.fault)
        XCTAssertEqual(self.hw.modes[0], 1)
    }
    func testStaleTargetAfterAWriteIsNotAnotherProgram() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        let written = self.hw.targets
        // The firmware still shows the system's own target for a moment after the write.
        self.hw.targets = [0: 3671, 1: 3959]
        self.c.heartbeat(from: self.app, at: 3)
        self.c.tick(at: 4)
        self.hw.targets = written
        self.c.heartbeat(from: self.app, at: 5)
        self.c.tick(at: 6)
        self.c.tick(at: 8)
        self.c.heartbeat(from: self.app, at: 9)
        self.c.tick(at: 10)
        XCTAssertEqual(self.c.status.state, .curve)
        XCTAssertNil(self.c.status.fault)
    }
    func testClampedTargetIsNotMistakenForAnotherProgram() {
        // The driver raises 900 to the fan minimum; the read-back is what gets compared later.
        self.hw.clampToMinimum = true
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 900, from: self.app, at: 0))
        XCTAssertEqual(self.hw.targets[0], 1350)
        self.c.tick(at: 2)
        XCTAssertEqual(self.c.status.state, .manual)
        XCTAssertEqual(self.c.status.targets, [0: 1350])
    }
    func testDoesNotTakeAFanAnotherProgramForced() {
        self.hw.modes[1] = 1
        self.hw.targets[1] = 2200
        self.assertRejected(self.c.setManualSpeed(1, rpm: 3000, from: self.app, at: 0), .heldByAnother)
        self.assertRejected(self.c.setManualMode(1, forced: true, from: self.app, at: 0), .heldByAnother)
        XCTAssertTrue(self.hw.log.isEmpty)
        XCTAssertTrue(self.c.isIdle)
    }
    func testCurveStepsAsideFromAFanAnotherProgramForced() {
        self.hw.modes[1] = 1
        self.hw.targets[1] = 2200
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.log, ["force 0 3749", "release 0"])
        XCTAssertEqual(self.hw.modes[1], 1)
        XCTAssertEqual(self.hw.targets[1], 2200)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertNotNil(self.c.status.fault)
    }
    func testAutomaticRequestForAFanWeDoNotHoldWritesNothing() {
        self.hw.modes = [0: 1, 1: 1] // forced by some other tool
        self.assertSuccess(self.c.setManualMode(0, forced: false, from: self.app, at: 0))
        self.assertSuccess(self.c.setManualMode(1, forced: false, from: self.app, at: 0))
        XCTAssertTrue(self.c.disarm())
        XCTAssertTrue(self.hw.log.isEmpty)
    }
    func testRecoveryReleasesOnlyRecordedFans() {
        self.hw.modes = [0: 1, 1: 1] // fan 1 is forced by some other tool
        self.c.recover(fans: [])
        XCTAssertTrue(self.hw.log.isEmpty)
        self.c.recover(fans: [0])
        XCTAssertEqual(self.hw.log, ["release 0"])
        XCTAssertEqual(self.hw.modes[1], 1)
        XCTAssertEqual(self.persisted, [[]])
        XCTAssertTrue(self.c.isIdle)
    }
    func testRecoveryKeepsTheRecordUntilReleaseWorks() {
        self.hw.modes = [0: 1, 1: 0]
        self.hw.count = nil // even the fan count is unreadable
        self.hw.failRelease = [0]
        self.c.recover(fans: [0])
        XCTAssertTrue(self.persisted.isEmpty) // record on disk is left as it was
        XCTAssertFalse(self.c.isIdle)
        self.c.tick(at: 2)
        XCTAssertFalse(self.c.isIdle)
        self.hw.failRelease = []
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.persisted, [[]])
        XCTAssertTrue(self.c.isIdle)
    }
    func testHalfFailedSpeedCommandIsHandedBack() {
        self.hw.failForceAfterMode = [0]
        self.assertRejected(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0), .writeFailed)
        XCTAssertEqual(self.hw.modes[0], 0)
        XCTAssertEqual(self.persisted, [[0], []])
        XCTAssertTrue(self.c.isIdle)
    }
    func testHalfFailedSpeedCommandStaysOurResponsibilityUntilReleased() {
        self.hw.failForceAfterMode = [0]
        self.hw.failRelease = [0]
        self.assertRejected(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0), .writeFailed)
        XCTAssertEqual(self.hw.modes[0], 1)
        XCTAssertEqual(self.persisted, [[0]])
        XCTAssertFalse(self.c.isIdle)
        self.hw.failRelease = []
        self.c.tick(at: 2)
        XCTAssertEqual(self.hw.modes[0], 0)
        XCTAssertTrue(self.c.isIdle)
    }
    func testHalfFailedCurveWriteIsHandedBack() {
        self.assertSuccess(self.arm())
        self.hw.failForceAfterMode = [1]
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.isIdle)
    }
    func testFanIsNotForcedWhenTheRecordCannotBeWritten() {
        self.persistWorks = false
        self.assertRejected(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0), .persistFailed)
        self.assertRejected(self.c.setManualMode(0, forced: true, from: self.app, at: 0), .persistFailed)
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertTrue(self.hw.log.isEmpty)
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testSecondClientIsRejectedWhileALeaseIsActive() {
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0))
        self.assertRejected(self.c.setManualSpeed(1, rpm: 3000, from: "other", at: 1), .busy)
        self.assertRejected(self.c.setManualMode(1, forced: true, from: "other", at: 1), .busy)
        self.assertRejected(self.c.armCurve(self.quick, sensors: ["Tp01"], guardSensors: [], from: "other", at: 1), .busy)
        // The first app leaving still hands its fan back.
        self.c.clientGone(self.app)
        XCTAssertTrue(self.hw.allAutomatic)
        self.assertSuccess(self.c.setManualSpeed(1, rpm: 3000, from: "other", at: 2))
    }
    func testAutomaticRequestDuringCurveReleasesEveryFan() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.assertSuccess(self.c.setManualMode(0, forced: false, from: self.app, at: 3))
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertEqual(self.c.status.state, .idle)
        XCTAssertTrue(self.c.isIdle)
    }
    func testIdleControllerNeverTouchesFans() {
        self.hw.modes = [0: 1, 1: 1]
        self.hw.temperatures["Tp01"] = 100
        for t in 0..<50 { self.c.tick(at: Double(t)) }
        self.c.willSleep()
        self.c.didWake()
        self.c.clientGone(self.app)
        self.c.shutdown()
        XCTAssertTrue(self.hw.log.isEmpty)
    }

    // MARK: - manual

    func testManualModeAndSpeed() {
        self.assertSuccess(self.c.setManualMode(0, forced: true, from: self.app, at: 0))
        XCTAssertEqual(self.hw.modes[0], 1)
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 2500, from: self.app, at: 1))
        XCTAssertEqual(self.hw.targets[0], 2500)
        XCTAssertEqual(self.c.status.state, .manual)
        self.assertSuccess(self.c.setManualMode(0, forced: false, from: self.app, at: 2))
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertTrue(self.c.isIdle)
    }
    func testManualCommandStopsCurve() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 2000, from: self.app, at: 3))
        self.hw.log = []
        self.heat(90)
        self.c.heartbeat(from: self.app, at: 4)
        self.c.tick(at: 4)
        XCTAssertTrue(self.hw.log.isEmpty)
        XCTAssertEqual(self.c.status.state, .manual)
    }
    func testManualRejectsUnknownFan() {
        self.assertRejected(self.c.setManualSpeed(2, rpm: 2000, from: self.app, at: 0), .invalidFan)
        self.assertRejected(self.c.setManualSpeed(-1, rpm: 2000, from: self.app, at: 0), .invalidFan)
        self.assertRejected(self.c.setManualMode(9, forced: true, from: self.app, at: 0), .invalidFan)
    }
    func testDisarmHandsBackAndClearsFault() {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        XCTAssertTrue(self.c.disarm())
        XCTAssertTrue(self.hw.allAutomatic)
        XCTAssertNil(self.c.status.fault)
        XCTAssertTrue(self.c.isIdle)
    }
    func testShutdownHandsBack() {
        self.assertSuccess(self.c.setManualSpeed(0, rpm: 3000, from: self.app, at: 0))
        self.assertSuccess(self.c.setManualSpeed(1, rpm: 3000, from: self.app, at: 0))
        self.c.shutdown()
        XCTAssertTrue(self.hw.allAutomatic)
    }
    func testStatusRoundTripsThroughJSON() throws {
        self.assertSuccess(self.arm())
        self.heat(80)
        self.c.tick(at: 2)
        let data = try JSONEncoder().encode(self.c.status)
        XCTAssertEqual(try JSONDecoder().decode(FanControlStatus.self, from: data), self.c.status)
    }
}
