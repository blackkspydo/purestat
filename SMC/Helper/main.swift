//
//  main.swift
//  Helper
//
//  Created by Serhiy Mytrovtsiy on 17/11/2022
//  Using Swift 5.0
//  Running on macOS 13.0
//
//  Copyright © 2022 Serhiy Mytrovtsiy. All rights reserved.
//

import Foundation
import Security
import IOKit
import IOKit.pwr_mgt

let helper = Helper()
helper.run()

final class HelperConnectionState {
    private let lock = NSLock()
    private var connections = [NSXPCConnection]()
    private var hadConnection = false
    private var stopping = false
    
    func accept(_ connection: NSXPCConnection) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.stopping else { return false }
        self.connections.append(connection)
        self.hadConnection = true
        return true
    }
    
    func remove(_ connection: NSXPCConnection) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.connections.removeAll { $0 === connection }
    }
    
    func beginShutdownIfIdle() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.hadConnection && self.connections.isEmpty else { return false }
        self.stopping = true
        return true
    }
}

/// The real fans, reached through SMC inside this process.
final class SMCFanHardware: FanHardware {
    let smc = SMC()
    
    func fanCount() -> Int? {
        guard let count = self.smc.getValue("FNum"), count.isFinite, count >= 0, count <= 10 else { return nil }
        return Int(count)
    }
    func fanRange(_ id: Int) -> (min: Double, max: Double)? {
        guard let min = self.smc.getValue("F\(id)Mn"), let max = self.smc.getValue("F\(id)Mx") else { return nil }
        return (min, max)
    }
    func temperature(_ key: String) -> Double? { self.smc.getValue(key) }
    func fanMode(_ id: Int) -> Int? { self.smc.fanMode(id) }
    func fanTarget(_ id: Int) -> Double? { self.smc.fanTarget(id) }
    func force(_ id: Int, rpm: Int) -> Bool {
        #if !arch(arm64)
        guard self.smc.setFanMode(id, mode: .forced) else { return false }
        #endif
        return self.smc.setFanSpeed(id, speed: rpm)
    }
    func forceMode(_ id: Int) -> Bool { self.smc.setFanMode(id, mode: .forced) }
    func release(_ id: Int) -> Bool {
        #if arch(arm64)
        return self.smc.releaseFan(id)
        #else
        return self.smc.setFanMode(id, mode: .automatic)
        #endif
    }
}

// IOKit power messages are C macros and do not reach Swift.
private let powerMessageCanSystemSleep: UInt32 = 0xE0000270
private let powerMessageSystemWillSleep: UInt32 = 0xE0000280
private let powerMessageSystemHasPoweredOn: UInt32 = 0xE0000300

class Helper: NSObject, NSXPCListenerDelegate, HelperProtocol {
    private let listener: NSXPCListener
    /// Every fan read, write and decision happens on this one queue, in order.
    private let smcQueue = DispatchQueue(label: "com.blackkspydo.purestat.SMC.Helper.smcQueue")
    
    static let allowedClientIdentifier = "com.blackkspydo.purestat"
    
    private let connectionState = HelperConnectionState()
    private var shouldQuitCheckInterval = 1.0
    
    private let hardware = SMCFanHardware()
    private lazy var controller = FanController(hardware: self.hardware)
    /// Lists the fans this helper is responsible for, and exists only while there are any.
    /// If the process dies, launchd restarts it (KeepAlive/PathState in the launchd plist)
    /// and the new process hands exactly those fans back.
    private let holdingMarker = "/var/run/com.blackkspydo.purestat.SMC.Helper.holding"
    
    private var timer: DispatchSourceTimer?
    private var timerRunning = false
    private var signalSources: [DispatchSourceSignal] = []
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    fileprivate var rootPowerPort: io_connect_t = 0
    
    override init() {
        self.listener = NSXPCListener(machServiceName: "com.blackkspydo.purestat.SMC.Helper")
        super.init()
        self.listener.delegate = self
    }
    
    public func run() {
        let args = CommandLine.arguments.dropFirst()
        if !args.isEmpty && args.first == "uninstall" {
            NSLog("detected uninstall command")
            if let val = args.last, let pid: pid_t = Int32(val) {
                while kill(pid, 0) == 0 {
                    usleep(50000)
                }
            }
            self.uninstallHelper()
            exit(0)
        }
        
        self.smcQueue.sync { self.setupControl() }
        self.listener.resume()
        while !(self.controllerIsIdle() && self.connectionState.beginShutdownIfIdle()) {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: self.shouldQuitCheckInterval))
        }
        self.listener.invalidate()
        self.smcQueue.sync { _ = self.controller.shutdown() }
    }
    
    // MARK: - control lifecycle (smcQueue)
    
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    
    private func controllerIsIdle() -> Bool {
        self.smcQueue.sync { self.controller.isIdle }
    }
    
    private func setupControl() {
        self.controller.log = { NSLog("%@", $0) }
        let marker = self.holdingMarker
        var recorded: [Int] = []
        if let text = try? String(contentsOfFile: marker, encoding: .utf8) {
            let count = self.hardware.fanCount()
            recorded = text.split(separator: ",").compactMap { Int($0) }
            // A record that cannot be read back still means "something was held".
            if recorded.isEmpty { recorded = Array(0..<(count ?? 0)) }
            // Never wait on a fan that does not exist.
            if let count { recorded = recorded.filter { $0 < count } }
            if recorded.isEmpty { try? FileManager.default.removeItem(atPath: marker) }
        }
        self.controller.persistHolding = { ids in
            if ids.isEmpty {
                do {
                    try FileManager.default.removeItem(atPath: marker)
                } catch {
                    return !FileManager.default.fileExists(atPath: marker)
                }
                return true
            }
            let text = ids.map(String.init).joined(separator: ",")
            do {
                try text.write(toFile: marker, atomically: true, encoding: .utf8)
                return true
            } catch {
                NSLog("could not record held fans: \(error.localizedDescription)")
                return false
            }
        }
        self.controller.recover(fans: recorded)
        
        // Sleep must be registered before any command can take a fan.
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        self.rootPowerPort = IORegisterForSystemPower(refcon, &self.powerPort, { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let helper = Unmanaged<Helper>.fromOpaque(refcon).takeUnretainedValue()
            helper.handlePower(messageType, argument: messageArgument)
        }, &self.powerNotifier)
        if self.rootPowerPort != 0, let port = self.powerPort {
            IONotificationPortSetDispatchQueue(port, self.smcQueue)
        } else {
            NSLog("could not register for sleep notifications; fan control is disabled")
        }
        
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: self.smcQueue)
            source.setEventHandler { [weak self] in
                // A few bounded attempts. Anything still held stays in the record on disk
                // for the next helper process.
                for _ in 0..<5 {
                    if self?.controller.shutdown() ?? true { break }
                    usleep(200_000)
                }
                exit(0)
            }
            source.resume()
            self.signalSources.append(source)
        }
        
        let timer = DispatchSource.makeTimerSource(queue: self.smcQueue)
        timer.schedule(deadline: .now() + 2, repeating: .seconds(2), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.controller.tick(at: self.now)
            self.updateTimer()
        }
        self.timer = timer
        // Recovery may have left a hand-back to retry.
        self.updateTimer()
    }
    
    /// The loop only runs while there is something to watch.
    private func updateTimer() {
        let needed = !self.controller.isIdle
        guard needed != self.timerRunning else { return }
        self.timerRunning = needed
        if needed {
            self.timer?.schedule(deadline: .now() + 2, repeating: .seconds(2), leeway: .milliseconds(250))
            self.timer?.resume()
        } else {
            self.timer?.suspend()
        }
    }
    
    fileprivate func handlePower(_ messageType: UInt32, argument: UnsafeMutableRawPointer?) {
        switch messageType {
        case powerMessageCanSystemSleep:
            IOAllowPowerChange(self.rootPowerPort, Int(bitPattern: argument))
        case powerMessageSystemWillSleep:
            // Hand back first, then let the system sleep, whether or not the hand-back worked.
            self.controller.willSleep()
            self.updateTimer()
            IOAllowPowerChange(self.rootPowerPort, Int(bitPattern: argument))
        case powerMessageSystemHasPoweredOn:
            self.controller.didWake()
            self.updateTimer()
        default:
            break
        }
    }
    
    /// Runs one command on the fan queue for the calling connection.
    private func command<T>(_ body: (FanController.Client) -> T) -> T? {
        guard self.rootPowerPort != 0, let connection = NSXPCConnection.current() else { return nil }
        let client = FanController.Client(ObjectIdentifier(connection))
        return self.smcQueue.sync {
            let result = body(client)
            self.updateTimer()
            return result
        }
    }
    
    private func clientGone(_ connection: NSXPCConnection) {
        let client = FanController.Client(ObjectIdentifier(connection))
        self.smcQueue.async {
            self.controller.clientGone(client)
            self.updateTimer()
        }
    }
    
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        do {
            guard let token = CodesignCheck.auditToken(for: newConnection) else {
                NSLog("unable to read audit token, dropping")
                return false
            }
            let isValid = try CodesignCheck.codeSigningMatches(auditToken: token)
            if !isValid {
                NSLog("invalid connection, dropping")
                return false
            }
            // Same certificate is not enough: only the Stats app itself may drive the fans.
            guard try CodesignCheck.identifier(forAuditToken: token) == Helper.allowedClientIdentifier else {
                NSLog("connection is not from the Stats app, dropping")
                return false
            }
        } catch {
            NSLog("error checking code signing: \(error)")
            return false
        }
        
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = self
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            guard let connection = newConnection else { return }
            self?.clientGone(connection)
            self?.connectionState.remove(connection)
        }
        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            guard let connection = newConnection else { return }
            self?.clientGone(connection)
        }
        
        guard self.connectionState.accept(newConnection) else { return false }
        newConnection.resume()
        
        return true
    }
    
    private func uninstallHelper() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.qualityOfService = QualityOfService.userInitiated
        process.arguments = ["unload", "/Library/LaunchDaemons/com.blackkspydo.purestat.SMC.Helper.plist"]
        do {
            try process.run()
            process.waitUntilExit()
            
            if process.terminationStatus != .zero {
                NSLog("termination code: \(process.terminationStatus)")
            }
            NSLog("unloaded from launchctl")
        } catch let err {
            NSLog("launchctl unload: \(err)")
        }
        
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: "/Library/LaunchDaemons/com.blackkspydo.purestat.SMC.Helper.plist"))
        } catch let err {
            NSLog("plist deletion: \(err)")
        }
        NSLog("property list deleted")
        
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.blackkspydo.purestat.SMC.Helper"))
        } catch let err {
            NSLog("helper deletion: \(err)")
        }
        NSLog("smc helper deleted")
    }
}

extension Helper {
    func version(completion: (String) -> Void) {
        completion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
    }
    
    /// Kept for older app builds. The helper no longer runs an external tool.
    func setSMCPath(_ path: String) {}
    
    // The older calls answer with a string on success and nil on failure.
    func setFanMode(id: Int, mode: Int, completion: (String?) -> Void) {
        let forced = mode == FanMode.forced.rawValue
        let result = self.command { self.controller.setManualMode(id, forced: forced, from: $0, at: self.now) }
        completion(self.legacyReply(result, what: "set fan mode"))
    }
    
    func setFanSpeed(id: Int, value: Int, completion: (String?) -> Void) {
        let result = self.command { self.controller.setManualSpeed(id, rpm: value, from: $0, at: self.now) }
        completion(self.legacyReply(result, what: "set fan speed"))
    }
    
    func resetFanControl(completion: (String?) -> Void) {
        let released = self.command { _ -> Bool in
            var ok = self.controller.disarm()
            #if arch(arm64)
            // Chips that gate fan control behind Ftst need that gate closed again.
            if self.hardware.smc.usesFtst && !self.hardware.smc.resetFanControl() { ok = false }
            #endif
            return ok
        }
        if released != true { NSLog("error reset fan control") }
        completion(released == true ? "" : nil)
    }
    
    func armCurve(config: Data, sensors: [String], guardSensors: [String], completion: (String?) -> Void) {
        guard config.count < 16_384, sensors.count <= 32, guardSensors.count <= 64,
              let decoded = try? JSONDecoder().decode(FanCurveConfig.self, from: config) else {
            completion(FanController.Rejection.invalidConfig.rawValue)
            return
        }
        let result = self.command {
            self.controller.armCurve(decoded, sensors: sensors, guardSensors: guardSensors, from: $0, at: self.now)
        }
        switch result {
        case .success: completion(nil)
        case .failure(let rejection):
            NSLog("curve refused: \(rejection.rawValue)")
            completion(rejection.rawValue)
        case .none: completion("fan control is not available")
        }
    }
    
    func heartbeat(completion: (Data?) -> Void) {
        let status = self.command { client -> FanControlStatus in
            self.controller.heartbeat(from: client, at: self.now)
            return self.controller.status
        }
        completion(status.flatMap { try? JSONEncoder().encode($0) })
    }
    
    func disarm(completion: (Bool) -> Void) {
        completion(self.command { _ in self.controller.disarm() } ?? false)
    }
    
    private func legacyReply(_ result: Result<Void, FanController.Rejection>?, what: String) -> String? {
        switch result {
        case .success: return ""
        case .failure(let rejection):
            NSLog("error \(what): \(rejection.rawValue)")
            return nil
        case .none:
            NSLog("error \(what): fan control is not available")
            return nil
        }
    }
    
    func uninstall() {
        self.smcQueue.sync { _ = self.controller.shutdown() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.blackkspydo.purestat.SMC.Helper")
        process.qualityOfService = QualityOfService.userInitiated
        process.arguments = ["uninstall", String(getpid())]
        do {
            try process.run()
        } catch let err {
            NSLog("uninstall: \(err)")
        }
        exit(0)
    }
}

// https://github.com/duanefields/VirtualKVM/blob/master/VirtualKVM/CodesignCheck.swift
enum CodesignCheckError: Error {
    case message(String)
}

struct CodesignCheck {
    public static func auditToken(for connection: NSXPCConnection) -> audit_token_t? {
        let raw = connection.value(forKey: "auditToken")
        var token = audit_token_t()
        if let value = raw as? NSValue {
            withUnsafeMutableBytes(of: &token) { value.getValue($0.baseAddress!, size: $0.count) }
            return token
        }
        if let data = raw as? Data, data.count == MemoryLayout<audit_token_t>.size {
            _ = withUnsafeMutableBytes(of: &token) { data.copyBytes(to: $0) }
            return token
        }
        return nil
    }
    
    public static func codeSigningMatches(auditToken token: audit_token_t) throws -> Bool {
        let selfCerts = try self.codeSigningCertificatesForSelf()
        guard !selfCerts.isEmpty else { return false }
        let clientCerts = try self.codeSigningCertificates(forAuditToken: token)
        return selfCerts == clientCerts
    }
    
    /// The signing identifier (bundle identifier) of the process behind a connection.
    public static func identifier(forAuditToken token: audit_token_t) throws -> String? {
        guard let secStaticCode = try self.secStaticCode(forAuditToken: token),
              let info = try self.secCodeInfo(forStaticCode: secStaticCode) else { return nil }
        return info[kSecCodeInfoIdentifier as String] as? String
    }
    
    public static func matchesSelf(path: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        do {
            let selfCerts = try self.codeSigningCertificatesForSelf()
            let fileCerts = try self.codeSigningCertificates(forStaticCode: code)
            return !selfCerts.isEmpty && selfCerts == fileCerts
        } catch {
            return false
        }
    }
    
    private static func codeSigningCertificatesForSelf() throws -> [SecCertificate] {
        guard let secStaticCode = try secStaticCodeSelf() else { return [] }
        return try codeSigningCertificates(forStaticCode: secStaticCode)
    }
    
    private static func codeSigningCertificates(forAuditToken token: audit_token_t) throws -> [SecCertificate] {
        guard let secStaticCode = try secStaticCode(forAuditToken: token) else { return [] }
        return try codeSigningCertificates(forStaticCode: secStaticCode)
    }
    
    private static func executeSecFunction(_ secFunction: () -> (OSStatus) ) throws {
        let osStatus = secFunction()
        guard osStatus == errSecSuccess else {
            throw CodesignCheckError.message(String(describing: SecCopyErrorMessageString(osStatus, nil)))
        }
    }
    
    private static func secStaticCodeSelf() throws -> SecStaticCode? {
        var secCodeSelf: SecCode?
        try executeSecFunction { SecCodeCopySelf(SecCSFlags(rawValue: 0), &secCodeSelf) }
        guard let secCode = secCodeSelf else {
            throw CodesignCheckError.message("SecCode returned empty from SecCodeCopySelf")
        }
        return try secStaticCode(forSecCode: secCode)
    }
    
    private static func secStaticCode(forAuditToken token: audit_token_t) throws -> SecStaticCode? {
        let tokenData = withUnsafeBytes(of: token) { Data($0) } as CFData
        var secCodeToken: SecCode?
        try executeSecFunction { SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &secCodeToken) }
        guard let secCode = secCodeToken else {
            throw CodesignCheckError.message("SecCode returned empty from SecCodeCopyGuestWithAttributes")
        }
        return try secStaticCode(forSecCode: secCode)
    }
    
    private static func secStaticCode(forSecCode secCode: SecCode) throws -> SecStaticCode? {
        var secStaticCodeCopy: SecStaticCode?
        try executeSecFunction { SecCodeCopyStaticCode(secCode, [], &secStaticCodeCopy) }
        guard let secStaticCode = secStaticCodeCopy else {
            throw CodesignCheckError.message("SecStaticCode returned empty from SecCodeCopyStaticCode")
        }
        return secStaticCode
    }
    
    private static func isValid(secStaticCode: SecStaticCode) throws {
        try executeSecFunction { SecStaticCodeCheckValidity(secStaticCode, SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSCheckNestedCode), nil) }
    }
    
    private static func secCodeInfo(forStaticCode secStaticCode: SecStaticCode) throws -> [String: Any]? {
        try isValid(secStaticCode: secStaticCode)
        var secCodeInfoCFDict: CFDictionary?
        try executeSecFunction { SecCodeCopySigningInformation(secStaticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &secCodeInfoCFDict) }
        guard let secCodeInfo = secCodeInfoCFDict as? [String: Any] else {
            throw CodesignCheckError.message("CFDictionary returned empty from SecCodeCopySigningInformation")
        }
        return secCodeInfo
    }
    
    private static func codeSigningCertificates(forStaticCode secStaticCode: SecStaticCode) throws -> [SecCertificate] {
        guard
            let secCodeInfo = try secCodeInfo(forStaticCode: secStaticCode),
            let secCertificates = secCodeInfo[kSecCodeInfoCertificates as String] as? [SecCertificate] else { return [] }
        return secCertificates
    }
}
