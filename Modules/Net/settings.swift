//
//  settings.swift
//  Net
//
//  Created by Serhiy Mytrovtsiy on 06/07/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit
import SystemConfiguration

private let textPresets: [(name: String, template: String)] = [
    ("Public IP and status", "$addr.public - $status"),
    ("Public IP, Wi-Fi and status", "$addr.public - $wifi.ssid - $status"),
    ("Download and upload", "↓ $download ↑ $upload"),
    ("Wi-Fi name", "$wifi.ssid")
]

private let textVariableGroups: [(title: String, items: [TextWidgetVariable])] = [
    ("Traffic", [
        TextWidgetVariable("$download", "Download speed"),
        TextWidgetVariable("$upload", "Upload speed"),
        TextWidgetVariable("$download.total", "Total downloaded"),
        TextWidgetVariable("$upload.total", "Total uploaded")
    ]),
    ("Status", [
        TextWidgetVariable("$status", "Online or offline"),
        TextWidgetVariable("$type", "Connection type"),
        TextWidgetVariable("$icmp.status", "Connectivity check"),
        TextWidgetVariable("$icmp.latency", "Latency")
    ]),
    ("Address", [
        TextWidgetVariable("$addr.public", "Public IP"),
        TextWidgetVariable("$addr.publicV4", "Public IPv4"),
        TextWidgetVariable("$addr.publicV6", "Public IPv6"),
        TextWidgetVariable("$addr.private", "Local IP"),
        TextWidgetVariable("$addr.privateV4", "Local IPv4"),
        TextWidgetVariable("$addr.privateV6", "Local IPv6"),
        TextWidgetVariable("$addr.countryCode", "Country code"),
        TextWidgetVariable("$addr.flag", "Country flag")
    ]),
    ("Wi-Fi", [
        TextWidgetVariable("$wifi.ssid", "Network name"),
        TextWidgetVariable("$wifi.RSSI", "Signal strength"),
        TextWidgetVariable("$wifi.noise", "Noise"),
        TextWidgetVariable("$wifi.transmitRate", "Transmit rate"),
        TextWidgetVariable("$wifi.standard", "Wi-Fi standard"),
        TextWidgetVariable("$wifi.security", "Security"),
        TextWidgetVariable("$wifi.mode", "Mode"),
        TextWidgetVariable("$wifi.channel", "Channel"),
        TextWidgetVariable("$wifi.channelBand", "Band"),
        TextWidgetVariable("$wifi.channelWidth", "Channel width"),
        TextWidgetVariable("$wifi.channelNumber", "Channel number"),
        TextWidgetVariable("$wifi.bssid", "Access point (BSSID)")
    ]),
    ("Interface", [
        TextWidgetVariable("$interface.displayName", "Interface name"),
        TextWidgetVariable("$interface.BSDName", "BSD name"),
        TextWidgetVariable("$interface.address", "MAC address")
    ])
]

internal class Settings: NSStackView, Settings_v, NSTextFieldDelegate {
    private var numberOfProcesses: Int = 8
    private var readerType: String = "interface"
    private var usageReset: String = AppUpdateInterval.never.rawValue
    private var VPNModeState: Bool = false
    private var widgetActivationThresholdState: Bool = false
    private var widgetActivationThreshold: Int = 0
    private var widgetActivationThresholdSize: SizeUnit = .MB
    private var connectivityICMPHost: String = "1.1.1.1"
    private var connectivityHTTPHost: String = "https://google.com"
    private var updateConnectivityIntervalValue: Int = 1
    private var connectivityMode: ConnectivityReader.ConnectivityMode = .icmp
    private var publicIPState: Bool = true
    private var publicIPRefreshInterval: String = "never"
    private var baseValue: String = "byte"
    private var speedUnitValue: String = NetworkSpeedUnitAuto
    private var textValue: String = "$addr.public - $status"
    
    public var callback: (() -> Void) = {}
    public var callbackWhenUpdateNumberOfProcesses: (() -> Void) = {}
    public var usageResetCallback: (() -> Void) = {}
    public var connectivityHostCallback: ((_ newState: Bool) -> Void) = { _ in }
    public var setInterval: ((_ value: Int) -> Void) = {_ in }
    public var publicIPRefreshIntervalCallback: (() -> Void) = {}
    
    private let title: String
    private var section: PreferencesSection? = nil
    private var widgetThresholdSection: PreferencesSection? = nil
    private var textEditor: TextWidgetEditor? = nil
    
    private var list: [Network_interface] = []
    
    private var vpnConnection: Bool {
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any], let scopes = settings["__SCOPED__"] as? [String: Any] {
            return scopes.keys.contains(where: { $0.contains("tap") || $0.contains("tun") || $0.contains("ppp") || $0.contains("ipsec") })
        }
        return false
    }
    
    private var connectivityHostField: NSTextField? = nil
    
    public init(_ module: ModuleType) {
        self.title = module.stringValue
        self.numberOfProcesses = Store.shared.int(key: "\(self.title)_processes", defaultValue: self.numberOfProcesses)
        self.readerType = Store.shared.string(key: "\(self.title)_reader", defaultValue: self.readerType)
        self.usageReset = Store.shared.string(key: "\(self.title)_usageReset", defaultValue: self.usageReset)
        self.VPNModeState = Store.shared.bool(key: "\(self.title)_VPNMode", defaultValue: self.VPNModeState)
        self.widgetActivationThresholdState = Store.shared.bool(key: "\(self.title)_widgetActivationThresholdState", defaultValue: self.widgetActivationThresholdState)
        self.widgetActivationThreshold = Store.shared.int(key: "\(self.title)_widgetActivationThreshold", defaultValue: self.widgetActivationThreshold)
        self.widgetActivationThresholdSize = SizeUnit.fromString(Store.shared.string(key: "\(self.title)_widgetActivationThresholdSize", defaultValue: self.widgetActivationThresholdSize.key))
        self.connectivityICMPHost = Store.shared.string(key: "\(self.title)_ICMPHost", defaultValue: self.connectivityICMPHost)
        self.connectivityHTTPHost = Store.shared.string(key: "\(self.title)_HTTPHost", defaultValue: self.connectivityHTTPHost)
        self.updateConnectivityIntervalValue = Store.shared.int(key: "\(self.title)_updateICMPInterval", defaultValue: self.updateConnectivityIntervalValue)
        self.connectivityMode = ConnectivityReader.ConnectivityMode(rawValue: Store.shared.string(key: "\(self.title)_connectivityMode", defaultValue: "icmp")) ?? .icmp
        self.publicIPState = Store.shared.bool(key: "\(self.title)_publicIP", defaultValue: self.publicIPState)
        self.publicIPRefreshInterval = Store.shared.string(key: "\(self.title)_publicIPRefreshInterval", defaultValue: self.publicIPRefreshInterval)
        self.baseValue = Store.shared.string(key: "\(self.title)_base", defaultValue: self.baseValue)
        self.speedUnitValue = networkSpeedUnit(from: Store.shared.string(key: "\(self.title)_speedUnit", defaultValue: self.speedUnitValue)).key
        self.textValue = Store.shared.string(key: "\(self.title)_textWidgetValue", defaultValue: self.textValue)
        
        super.init(frame: NSRect.zero)
        self.orientation = .vertical
        self.spacing = Constants.Settings.margin
        
        for interface in SCNetworkInterfaceCopyAll() as NSArray {
            if  let bsdName = SCNetworkInterfaceGetBSDName(interface as! SCNetworkInterface),
                let displayName = SCNetworkInterfaceGetLocalizedDisplayName(interface as! SCNetworkInterface) {
                self.list.append(Network_interface(displayName: displayName as String, BSDName: bsdName as String))
            }
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func load(widgets: [widget_t]) {
        self.subviews.forEach{ $0.removeFromSuperview() }
        
        self.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Number of top processes"), component: self.selectView(
                action: #selector(self.changeNumberOfProcesses),
                items: NumbersOfProcesses.map{ KeyValue_t(key: "\($0)", value: "\($0)") },
                selected: "\(self.numberOfProcesses)"
            ))
        ]))
        
        let interfaces = self.selectView(
            action: #selector(self.handleSelection),
            items: [],
            selected: ""
        )
        let selectedInterface = Store.shared.string(key: "\(self.title)_interface", defaultValue: "")
        let menu = NSMenu()
        let autodetection = NSMenuItem(title: localizedString("Autodetection"), action: nil, keyEquivalent: "")
        autodetection.identifier = NSUserInterfaceItemIdentifier(rawValue: "autodetection")
        autodetection.tag = 128
        menu.addItem(autodetection)
        menu.addItem(NSMenuItem.separator())
        self.list.forEach { (interface: Network_interface) in
            let interfaceMenu = NSMenuItem(title: "\(interface.displayName) (\(interface.BSDName))", action: nil, keyEquivalent: "")
            interfaceMenu.identifier = NSUserInterfaceItemIdentifier(rawValue: interface.BSDName)
            menu.addItem(interfaceMenu)
            if !selectedInterface.isEmpty && selectedInterface == interface.BSDName {
                interfaceMenu.state = .on
            }
        }
        interfaces.menu = menu
        interfaces.sizeToFit()
        if selectedInterface.isEmpty {
            interfaces.selectItem(withTag: 128)
        }
        
        var prefs: [PreferencesRow] = [
            PreferencesRow(localizedString("Reader type"), component: self.selectView(
                action: #selector(self.changeReaderType),
                items: NetworkReaders,
                selected: self.readerType
            )),
            PreferencesRow(localizedString("Network interface"), component: interfaces),
            PreferencesRow(localizedString("Base"), component: self.selectView(
                action: #selector(self.toggleBase),
                items: SpeedBase,
                selected: self.baseValue
            )),
            PreferencesRow(localizedString("Units"), component: self.selectView(
                action: #selector(self.toggleSpeedUnit),
                items: NetworkSpeedUnits,
                selected: self.speedUnitValue
            )),
            PreferencesRow(localizedString("Reset data usage"), component: self.selectView(
                action: #selector(self.toggleUsageReset),
                items: AppUpdateIntervals.filter({ $0.key != "Silent" }),
                selected: self.usageReset
            )),
            PreferencesRow(localizedString("Public IP"), component: self.switchView(
                action: #selector(self.togglePublicIPState),
                state: self.publicIPState
            )),
            PreferencesRow(localizedString("Auto-refresh public IP address"), component: self.selectView(
                action: #selector(self.toggleRefreshIPInterval),
                items: PublicIPAddressRefreshIntervals,
                selected: self.publicIPRefreshInterval
            ))
        ]
        if self.vpnConnection {
            prefs.append(PreferencesRow(localizedString("VPN mode"), component: self.switchView(
                action: #selector(self.toggleVPNMode),
                state: self.VPNModeState
            )))
        }
        let section = PreferencesSection(prefs)
        section.setRowVisibility(1, newState: self.readerType == "interface")
        section.setRowVisibility(6, newState: self.publicIPState)
        self.addArrangedSubview(section)
        self.section = section
        
        self.widgetThresholdSection = PreferencesSection([
            PreferencesRow(localizedString("Widget activation threshold"), component: PreferencesSwitch(
                action: self.toggleWidgetActivationThreshold, state: self.widgetActivationThresholdState, with: StepperInput(
                    self.widgetActivationThreshold, range: NSRange(location: 1, length: 1023),
                    unit: self.widgetActivationThresholdSize.key, units: SizeUnit.allCases,
                    callback: self.changeWidgetActivationThreshold, unitCallback: self.toggleWidgetActivationThresholdSize
                )
            ))
        ])
        self.addArrangedSubview(self.widgetThresholdSection!)
        self.widgetThresholdSection?.setRowVisibility(1, newState: self.widgetActivationThresholdState)
        
        var connectivityHost = self.connectivityICMPHost
        if self.connectivityMode == .http {
            connectivityHost = self.connectivityHTTPHost
        }
        
        let ICMPField = self.inputField(id: "ICMP", value: connectivityHost, placeholder: localizedString("Leave empty to disable the check"))
        self.connectivityHostField = ICMPField
        self.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Reader type"), component: self.selectView(
                action: #selector(self.changeConnectivityMode),
                items: [
                    KeyValue_t(key: "icmp", value: "ICMP"),
                    KeyValue_t(key: "http", value: "HTTP")
                ],
                selected: self.connectivityMode.rawValue
            )),
            PreferencesRow(localizedString("Connectivity host"), component: ICMPField) {
                NSWorkspace.shared.open(URL(string: "https://en.wikipedia.org/wiki/Internet_Control_Message_Protocol")!)
            },
            PreferencesRow(localizedString("Update interval"), component: self.selectView(
                action: #selector(self.changeICMPUpdateInterval),
                items: ReaderUpdateIntervals,
                selected: "\(self.updateConnectivityIntervalValue)"
            ))
        ]))
        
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
    
    private func inputField(id: String, value: String, placeholder: String) -> NSTextField {
        let field: NSTextField = NSTextField()
        field.identifier = NSUserInterfaceItemIdentifier(id)
        field.widthAnchor.constraint(equalToConstant: 250).isActive = true
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.textColor = .textColor
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.focusRingType = .none
        field.stringValue = value
        field.delegate = self
        field.placeholderString = placeholder
        return field
    }
    
    @objc private func handleSelection(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem, let id = item.identifier?.rawValue else { return }
        
        if id == "autodetection" {
            Store.shared.remove("\(self.title)_interface")
        } else {
            if let bsdName = item.identifier?.rawValue {
                Store.shared.set(key: "\(self.title)_interface", value: bsdName)
            }
        }
        
        self.callback()
    }
    @objc private func changeNumberOfProcesses(_ sender: NSMenuItem) {
        if let value = Int(sender.title) {
            self.numberOfProcesses = value
            Store.shared.set(key: "\(self.title)_processes", value: value)
            self.callbackWhenUpdateNumberOfProcesses()
        }
    }
    @objc private func changeReaderType(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.readerType = key
        Store.shared.set(key: "\(self.title)_reader", value: key)
        self.section?.setRowVisibility(1, newState: self.readerType == "interface")
        NotificationCenter.default.post(name: .resetTotalNetworkUsage, object: nil, userInfo: nil)
    }
    @objc private func toggleUsageReset(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.usageReset = key
        Store.shared.set(key: "\(self.title)_usageReset", value: key)
        Store.shared.remove("\(self.title)_usageReset_next")
        self.usageResetCallback()
    }
    @objc func toggleVPNMode(_ sender: NSControl) {
        self.VPNModeState = controlState(sender)
        Store.shared.set(key: "\(self.title)_VPNMode", value: self.VPNModeState)
    }
    @objc func toggleWidgetActivationThreshold(_ sender: NSControl) {
        self.widgetActivationThresholdState = controlState(sender)
        Store.shared.set(key: "\(self.title)_widgetActivationThresholdState", value: self.widgetActivationThresholdState)
        self.widgetThresholdSection?.setRowVisibility(1, newState: self.widgetActivationThresholdState)
    }
    @objc private func changeWidgetActivationThreshold(_ newValue: Int) {
        self.widgetActivationThreshold = newValue
        Store.shared.set(key: "\(self.title)_widgetActivationThreshold", value: newValue)
    }
    private func toggleWidgetActivationThresholdSize(_ newValue: KeyValue_p) {
        guard let newUnit = newValue as? SizeUnit else { return }
        self.widgetActivationThresholdSize = newUnit
        Store.shared.set(key: "\(self.title)_widgetActivationThresholdSize", value: self.widgetActivationThresholdSize.key)
        self.display()
    }
    
    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            if field.identifier == NSUserInterfaceItemIdentifier("ICMP") {
                if self.connectivityMode == .http {
                    self.connectivityHTTPHost = field.stringValue
                    Store.shared.set(key: "\(self.title)_HTTPHost", value: self.connectivityHTTPHost)
                    self.connectivityHostCallback(self.connectivityHTTPHost.isEmpty)
                } else {
                    self.connectivityICMPHost = field.stringValue
                    Store.shared.set(key: "\(self.title)_ICMPHost", value: self.connectivityICMPHost)
                    self.connectivityHostCallback(self.connectivityICMPHost.isEmpty)
                }
            }
        }
    }
    @objc private func changeICMPUpdateInterval(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let value = Int(key) else { return }
        self.updateConnectivityIntervalValue = value
        Store.shared.set(key: "\(self.title)_updateICMPInterval", value: value)
        self.setInterval(value)
    }
    
    @objc func togglePublicIPState(_ sender: NSControl) {
        self.publicIPState = controlState(sender)
        Store.shared.set(key: "\(self.title)_publicIP", value: self.publicIPState)
        self.section?.setRowVisibility(6, newState: self.publicIPState)
    }
    @objc private func toggleRefreshIPInterval(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.publicIPRefreshInterval = key
        Store.shared.set(key: "\(self.title)_publicIPRefreshInterval", value: self.publicIPRefreshInterval)
        self.publicIPRefreshIntervalCallback()
    }
    @objc private func toggleBase(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.baseValue = key
        Store.shared.set(key: "\(self.title)_base", value: self.baseValue)
    }
    @objc private func toggleSpeedUnit(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.speedUnitValue = networkSpeedUnit(from: key).key
        Store.shared.set(key: "\(self.title)_speedUnit", value: self.speedUnitValue)
    }
    @objc private func changeConnectivityMode(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.connectivityMode = ConnectivityReader.ConnectivityMode(rawValue: key) ?? .icmp
        Store.shared.set(key: "\(self.title)_connectivityMode", value: self.connectivityMode.rawValue)
        self.connectivityHostField?.stringValue = self.connectivityICMPHost
        if self.connectivityMode == .http {
            self.connectivityHostField?.stringValue = self.connectivityHTTPHost
        }
    }
}
