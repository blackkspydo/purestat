//
//  protocol.swift
//  Helper
//
//  Created by Serhiy Mytrovtsiy on 17/11/2022
//  Using Swift 5.0
//  Running on macOS 13.0
//
//  Copyright © 2022 Serhiy Mytrovtsiy. All rights reserved.
//

import Foundation

@objc public protocol HelperProtocol {
    func version(completion: @escaping (String) -> Void)
    func setSMCPath(_ path: String)
    
    func setFanMode(id: Int, mode: Int, completion: @escaping (String?) -> Void)
    func setFanSpeed(id: Int, value: Int, completion: @escaping (String?) -> Void)
    func resetFanControl(completion: @escaping (String?) -> Void)
    
    /// Starts the temperature curve. `config` is a JSON-encoded FanCurveConfig.
    /// The completion receives nil on success, otherwise the reason it was refused.
    func armCurve(config: Data, sensors: [String], guardSensors: [String], completion: @escaping (String?) -> Void)
    /// Keeps fan control alive; without it the helper hands the fans back within seconds.
    /// The completion receives a JSON-encoded FanControlStatus.
    func heartbeat(completion: @escaping (Data?) -> Void)
    /// Hands every fan back to the system. True when confirmed.
    func disarm(completion: @escaping (Bool) -> Void)
    
    func uninstall()
}
