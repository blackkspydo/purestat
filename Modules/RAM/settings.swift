//
//  settings.swift
//  Memory
//
//  Created by Serhiy Mytrovtsiy on 11/07/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

private let textPresets: [(name: String, template: String)] = [
    ("Used of total and pressure", "$mem.used/$mem.total ($pressure.value)"),
    ("Pressure", "Pressure: $pressure.value"),
    ("Pressure percentage", "Pressure: $pressure.percentage"),
    ("Free memory", "Free: $mem.free")
]

private let textVariableGroups: [(title: String, items: [TextWidgetVariable])] = [
    ("Memory", [
        TextWidgetVariable("$mem.used", "Used"),
        TextWidgetVariable("$mem.free", "Free"),
        TextWidgetVariable("$mem.total", "Total"),
        TextWidgetVariable("$mem.app", "App memory"),
        TextWidgetVariable("$mem.wired", "Wired"),
        TextWidgetVariable("$mem.compressed", "Compressed"),
        TextWidgetVariable("$mem.cache", "Cached"),
        TextWidgetVariable("$mem.active", "Active"),
        TextWidgetVariable("$mem.inactive", "Inactive"),
        TextWidgetVariable("$mem.swapins", "Pages swapped in"),
        TextWidgetVariable("$mem.swapouts", "Pages swapped out")
    ]),
    ("Pressure", [
        TextWidgetVariable("$pressure.value", "Pressure"),
        TextWidgetVariable("$pressure.percentage", "Pressure %"),
        TextWidgetVariable("$pressure.level", "Pressure level (1, 2, 4)")
    ]),
    ("Swap", [
        TextWidgetVariable("$swap.used", "Swap used"),
        TextWidgetVariable("$swap.free", "Swap free"),
        TextWidgetVariable("$swap.total", "Swap total")
    ])
]

internal class Settings: NSStackView, Settings_v {
    private var updateIntervalValue: Int = 1
    private var updateTopIntervalValue: Int = 1
    private var numberOfProcesses: Int = 8
    private var splitValueState: Bool = false
    private var notificationLevel: String = "Disabled"
    private var textValue: String = "$mem.used/$mem.total ($pressure.value)"
    private var combinedProcessesState: Bool = false
    
    private let title: String
    
    public var callback: (() -> Void) = {}
    public var callbackWhenUpdateNumberOfProcesses: (() -> Void) = {}
    public var setInterval: ((_ value: Int) -> Void) = {_ in }
    public var setTopInterval: ((_ value: Int) -> Void) = {_ in }
    
    private var textEditor: TextWidgetEditor? = nil
    
    public init(_ module: ModuleType) {
        self.title = module.stringValue
        self.updateIntervalValue = Store.shared.int(key: "\(self.title)_updateInterval", defaultValue: self.updateIntervalValue)
        self.updateTopIntervalValue = Store.shared.int(key: "\(self.title)_updateTopInterval", defaultValue: self.updateTopIntervalValue)
        self.numberOfProcesses = Store.shared.int(key: "\(self.title)_processes", defaultValue: self.numberOfProcesses)
        self.splitValueState = Store.shared.bool(key: "\(self.title)_splitValue", defaultValue: self.splitValueState)
        self.notificationLevel = Store.shared.string(key: "\(self.title)_notificationLevel", defaultValue: self.notificationLevel)
        self.textValue = Store.shared.string(key: "\(self.title)_textWidgetValue", defaultValue: self.textValue)
        self.combinedProcessesState = Store.shared.bool(key: "\(self.title)_combinedProcesses", defaultValue: self.combinedProcessesState)
        
        super.init(frame: NSRect.zero)
        
        self.orientation = .vertical
        self.distribution = .gravityAreas
        self.spacing = Constants.Settings.margin
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func load(widgets: [widget_t]) {
        self.subviews.forEach{ $0.removeFromSuperview() }
        
        self.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Update interval"), component: self.selectView(
                action: #selector(self.changeUpdateInterval),
                items: ReaderUpdateIntervals,
                selected: "\(self.updateIntervalValue)"
            )),
            PreferencesRow(localizedString("Update interval for top processes"), component: self.selectView(
                action: #selector(self.changeUpdateTopInterval),
                items: ReaderUpdateIntervals,
                selected: "\(self.updateTopIntervalValue)"
            ))
        ]))
        
        self.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Combined processes"), component: self.switchView(
                action: #selector(self.toggleCombinedProcesses),
                state: self.combinedProcessesState
            )),
            PreferencesRow(localizedString("Number of top processes"), component: self.selectView(
                action: #selector(self.changeNumberOfProcesses),
                items: NumbersOfProcesses.map{ KeyValue_t(key: "\($0)", value: "\($0)") },
                selected: "\(self.numberOfProcesses)"
            ))
        ]))
        
        if widgets.contains(.barChart) {
            self.addArrangedSubview(PreferencesSection([
                PreferencesRow(localizedString("Split the value (App/Wired/Compressed)"), component: self.switchView(
                    action: #selector(self.toggleSplitValue),
                    state: self.splitValueState
                ))
            ]))
        }
        
        if widgets.contains(where: { $0 == .text }) {
            let editor = TextWidgetEditor(value: self.textValue, presets: textPresets, groups: textVariableGroups) { [weak self] value in
                guard let self else { return }
                self.textValue = value
                Store.shared.set(key: "\(self.title)_textWidgetValue", value: value)
            }
            self.textEditor = editor
            self.addArrangedSubview(editor.section())
        }
    }
    
    @objc private func changeUpdateInterval(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let value = Int(key) else { return }
        self.updateIntervalValue = value
        Store.shared.set(key: "\(self.title)_updateInterval", value: value)
        self.setInterval(value)
    }
    @objc private func changeUpdateTopInterval(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let value = Int(key) else { return }
        self.updateTopIntervalValue = value
        Store.shared.set(key: "\(self.title)_updateTopInterval", value: value)
        self.setTopInterval(value)
    }
    @objc private func changeNumberOfProcesses(_ sender: NSMenuItem) {
        if let value = Int(sender.title) {
            self.numberOfProcesses = value
            Store.shared.set(key: "\(self.title)_processes", value: value)
            self.callbackWhenUpdateNumberOfProcesses()
        }
    }
    @objc private func toggleSplitValue(_ sender: NSControl) {
        self.splitValueState = controlState(sender)
        Store.shared.set(key: "\(self.title)_splitValue", value: self.splitValueState)
        self.callback()
    }
    @objc private func toggleCombinedProcesses(_ sender: NSControl) {
        self.combinedProcessesState = controlState(sender)
        Store.shared.set(key: "\(self.title)_combinedProcesses", value: self.combinedProcessesState)
        self.callback()
    }
}
