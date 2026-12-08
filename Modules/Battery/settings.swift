//
//  settings.swift
//  Battery
//
//  Created by Serhiy Mytrovtsiy on 15/07/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit
import SystemConfiguration

private let textVariableGroups: [(title: String, items: [TextWidgetVariable])] = [
    ("Battery", [
        TextWidgetVariable("$battery.level", "Charge level"),
        TextWidgetVariable("$battery.power", "Charging or draining power"),
        TextWidgetVariable("$battery.status", "Status (charging, on battery…)"),
        TextWidgetVariable("$battery.temperature", "Temperature"),
        TextWidgetVariable("$battery.health", "Health"),
        TextWidgetVariable("$battery.cycles", "Cycle count"),
        TextWidgetVariable("$battery.source", "Power source"),
        TextWidgetVariable("$battery.state", "Health condition"),
        TextWidgetVariable("$battery.current", "Current"),
        TextWidgetVariable("$battery.voltage", "Voltage")
    ]),
    ("Time", [
        TextWidgetVariable("$time.remaining", "Time left (to empty or full)"),
        TextWidgetVariable("$time.empty", "Time until empty"),
        TextWidgetVariable("$time.charge", "Time until full")
    ]),
    ("Charger", [
        TextWidgetVariable("$adapter.power", "Charger power in use"),
        TextWidgetVariable("$adapter.rating", "Charger rating"),
        TextWidgetVariable("$adapter.voltage", "Charger voltage"),
        TextWidgetVariable("$adapter.current", "Charger current"),
        TextWidgetVariable("$charging.current", "Charging current"),
        TextWidgetVariable("$charging.voltage", "Charging voltage")
    ]),
    ("Capacity", [
        TextWidgetVariable("$capacity.current", "Current capacity (mAh)"),
        TextWidgetVariable("$capacity.max", "Maximum capacity (mAh)"),
        TextWidgetVariable("$capacity.designed", "Design capacity (mAh)")
    ]),
    ("UPS", [
        TextWidgetVariable("$ups.level", "UPS charge level"),
        TextWidgetVariable("$ups.status", "UPS status"),
        TextWidgetVariable("$ups.name", "UPS name"),
        TextWidgetVariable("$ups.source", "UPS power source")
    ])
]

private let textPresets: [(name: String, template: String)] = [
    ("Power", "$battery.power"),
    ("Charge level", "$battery.level"),
    ("Charge and power", "$battery.level · $battery.power"),
    ("Charge and time left", "$battery.level · $time.remaining"),
    ("Status and temperature", "$battery.status · $battery.temperature"),
    ("Charger power", "$adapter.power")
]

internal class Settings: NSStackView, Settings_v {
    public var callback: (() -> Void) = {}
    public var callbackWhenUpdateNumberOfProcesses: (() -> Void) = {}

    private let title: String

    private var numberOfProcesses: Int = 8
    private var timeFormat: String = "short"
    private var textValue: String = "$battery.power"

    private var latestUsage: Battery_Usage? = nil
    private var textEditor: TextWidgetEditor? = nil

    public init(_ module: ModuleType) {
        self.title = module.stringValue
        self.numberOfProcesses = Store.shared.int(key: "\(self.title)_processes", defaultValue: self.numberOfProcesses)
        self.timeFormat = Store.shared.string(key: "\(self.title)_timeFormat", defaultValue: self.timeFormat)
        self.textValue = Store.shared.string(key: "\(self.title)_textWidgetValue", defaultValue: self.textValue)

        super.init(frame: NSRect.zero)
        self.orientation = .vertical
        self.spacing = Constants.Settings.margin
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func load(widgets: [widget_t]) {
        self.subviews.forEach{ $0.removeFromSuperview() }

        if widgets.contains(where: { $0 == .text }) {
            self.addArrangedSubview(self.textWidgetSection())
        }

        var rows: [NSView] = [
            PreferencesRow(
                localizedString("Number of top processes"),
                component: self.selectView(
                    action: #selector(self.changeNumberOfProcesses),
                    items: NumbersOfProcesses.map{ KeyValue_t(key: "\($0)", value: "\($0)") },
                    selected: "\(self.numberOfProcesses)"
                )
            )
        ]
        if widgets.contains(where: { $0 == .battery || $0 == .text }) {
            rows.append(PreferencesRow(
                localizedString("Time format"),
                component: self.selectView(
                    action: #selector(self.toggleTimeFormat),
                    items: ShortLong,
                    selected: self.timeFormat
                )
            ))
        }
        self.addArrangedSubview(PreferencesSection(rows))
    }

    public func usageCallback(_ value: Battery_Usage) {
        DispatchQueue.main.async {
            self.latestUsage = value
            self.textEditor?.refreshPreview()
        }
    }
    
    private func textWidgetSection() -> NSView {
        let editor = TextWidgetEditor(
            value: self.textValue,
            presets: textPresets,
            groups: textVariableGroups,
            render: { [weak self] template in
                guard let self, let usage = self.latestUsage else { return nil }
                return batteryWidgetText(template, usage, timeFormat: self.timeFormat)
            },
            onChange: { [weak self] value in
                guard let self else { return }
                self.textValue = value
                Store.shared.set(key: "\(self.title)_textWidgetValue", value: value)
                self.callback()
            }
        )
        self.textEditor = editor
        return editor.section()
    }
    
    // MARK: - Actions

    @objc private func changeNumberOfProcesses(_ sender: NSMenuItem) {
        if let value = Int(sender.title) {
            self.numberOfProcesses = value
            Store.shared.set(key: "\(self.title)_processes", value: value)
            self.callbackWhenUpdateNumberOfProcesses()
        }
    }
    @objc private func toggleTimeFormat(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.timeFormat = key
        Store.shared.set(key: "\(self.title)_timeFormat", value: key)
        self.textEditor?.refreshPreview()
        self.callback()
    }
}
