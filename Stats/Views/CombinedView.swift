//
//  CombinedView.swift
//  Stats
//
//  Created by Serhiy Mytrovtsiy on 09/01/2023
//  Using Swift 5.0
//  Running on macOS 13.1
//
//  Copyright © 2023 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class CombinedView: NSObject, NSGestureRecognizerDelegate {
    private var menuBarItem: NSStatusItem? = nil
    private var view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: 0, height: Constants.Widget.height))
    private var popup: PopupWindow? = nil
    private var popupView: Popup? = nil
    private var summaryValues: [ModuleType: Double] = [:]
    private var clickMonitor: Any? = nil
    private let summary: CombinedSummaryWidget = CombinedSummaryWidget()
    private let readouts: CombinedReadoutsWidget = CombinedReadoutsWidget()
    private lazy var hasFans: Bool = (SMC.shared.getValue("FNum") ?? 0) > 0
    
    private var status: Bool {
        Store.shared.bool(key: "CombinedModules", defaultValue: false) && !Store.shared.bool(key: "pause", defaultValue: false)
    }
    private var spacing: CGFloat {
        CGFloat(Int(Store.shared.string(key: "CombinedModules_spacing", defaultValue: "")) ?? 0)
    }
    private var separator: Bool {
        Store.shared.bool(key: "CombinedModules_separator", defaultValue: false)
    }
    
    private var activeModules: [Module] {
        modules.filter({ $0.enabled }).sorted(by: { $0.combinedPosition < $1.combinedPosition })
    }
    
    private var combinedModulesPopup: Bool {
        get { Store.shared.bool(key: "CombinedModules_popup", defaultValue: true) }
        set { Store.shared.set(key: "CombinedModules_popup", value: newValue) }
    }
    private var combinedModulesAlternateDetails: Bool {
        get { Store.shared.bool(key: "CombinedModules_alternateDetails", defaultValue: true) }
        set { Store.shared.set(key: "CombinedModules_alternateDetails", value: newValue) }
    }
    private var combinedModulesModifierKeys: [UInt16] {
        get { Store.shared.array(key: "CombinedModules_modifierKeys", defaultValue: [58]) as? [UInt16] ?? [58] }
        set { Store.shared.set(key: "CombinedModules_modifierKeys", value: newValue) }
    }
    
    override init() {
        super.init()
        
        modules.forEach { (m: Module) in
            m.menuBar.callback = { [weak self] in
                if let s = self?.status, s {
                    DispatchQueue.main.async(execute: {
                        self?.recalculate()
                    })
                }
            }
            m.summaryCallback = { [weak self] module, value in
                guard let self else { return }
                self.summary.setValue(for: module, with: value)
                self.summaryValues[module] = value
                self.popupView?.setSummary(module, value)
                guard self.status else { return }
                if CombinedModulesWidget.current.isSummaryWidget {
                    self.updateSummary()
                } else if CombinedModulesWidget.current == .readouts {
                    self.updateReadouts()
                }
            }
        }
        
        if self.status {
            self.enable()
        }
        
        self.clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handleAlternateClick(event)
        }
        
        // Development aid: opens the popup in a given layout and reports its window number,
        // so it can be captured without clicking the menu bar. Object is "layout|file".
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.blackkspydo.purestat.debug.combined"), object: nil, queue: .main) { [weak self] notification in
            guard let self, let parts = (notification.object as? String)?.split(separator: "|", maxSplits: 1), parts.count == 2 else { return }
            if let layout = CombinedLayout(rawValue: String(parts[0])), layout != CombinedLayout.current {
                CombinedLayout.current = layout
                NotificationCenter.default.post(name: .combinedLayout, object: nil, userInfo: nil)
            }
            if self.popup?.isVisible != true {
                self.togglePopup()
            }
            if parts[0].hasPrefix("open:") {
                let file = String(parts[1])
                self.openDetails(String(parts[0].dropFirst(5)))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let list = NSApp.windows.filter({ $0 is PopupWindow && $0.isVisible }).map({ "\($0.windowNumber) \($0.frame)" })
                    try? list.joined(separator: "\n").write(toFile: file, atomically: true, encoding: .utf8)
                }
                return
            }
            try? "\(self.popup?.windowNumber ?? 0)".write(toFile: String(parts[1]), atomically: true, encoding: .utf8)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(self.listenForStateChange), name: .toggleOneView, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.listenForReadings), name: .combinedReadings, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.listenForStateChange), name: .pause, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.listenForModuleRearrrange), name: .moduleRearrange, object: nil)
    }
    
    deinit {
        if let monitor = self.clickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        NotificationCenter.default.removeObserver(self, name: .toggleOneView, object: nil)
        NotificationCenter.default.removeObserver(self, name: .combinedReadings, object: nil)
        NotificationCenter.default.removeObserver(self, name: .pause, object: nil)
        NotificationCenter.default.removeObserver(self, name: .moduleRearrange, object: nil)
    }
    
    public func enable() {
        guard self.menuBarItem == nil else { return }
        
        self.menuBarItem = NSStatusBar.system.statusItem(withLength: 0)
        DispatchQueue.main.async(execute: {
            self.menuBarItem?.autosaveName = "CombinedModules"
        })
        self.menuBarItem?.button?.addSubview(self.view)
        self.menuBarItem?.button?.image = NSImage()
        self.menuBarItem?.button?.toolTip = localizedString("Combined modules")
        
        self.menuBarItem?.button?.target = self
        self.menuBarItem?.button?.action = #selector(self.handleClick)
        self.menuBarItem?.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        
        DispatchQueue.main.async(execute: {
            self.recalculate()
        })
    }
    
    public func disable() {
        self.popup?.setIsVisible(false)
        if let item = self.menuBarItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        self.menuBarItem = nil
    }
    
    private func recalculate() {
        guard self.status, self.menuBarItem != nil else { return }
        self.view.subviews.forEach({ $0.removeFromSuperview() })
        self.menuBarItem?.button?.toolTip = localizedString("Combined modules")
        self.menuBarItem?.button?.setAccessibilityLabel(localizedString("Combined modules"))
        
        if CombinedModulesWidget.current.isSummaryWidget {
            self.updateSummary()
            return
        }
        
        if CombinedModulesWidget.current == .readouts {
            self.updateReadouts()
            return
        }
        
        if CombinedModulesWidget.current == .icon {
            self.view.addSubview(AppIcon())
            self.view.setFrameSize(NSSize(width: AppIcon.size.width, height: self.view.frame.height))
            self.menuBarItem?.length = AppIcon.size.width
            return
        }
        
        let visibleModules = self.activeModules.filter({ !$0.menuBar.activeWidgets.isEmpty })
        var w: CGFloat = 0
        visibleModules.enumerated().forEach { (i, m) in
            if i != 0 {
                w += self.spacing
                if self.separator {
                    self.view.addSubview(SeparatorLineView(frame: NSRect(x: w, y: 3, width: 1, height: Constants.Widget.height-6)))
                    w += 3 + self.spacing
                }
            }
            self.view.addSubview(m.menuBar.view)
            m.menuBar.view.setFrameOrigin(NSPoint(x: w, y: 0))
            w += m.menuBar.view.frame.width
        }
        self.view.setFrameSize(NSSize(width: w, height: self.view.frame.height))
        self.menuBarItem?.length = w
    }
    
    private func updateSummary() {
        guard self.menuBarItem != nil else { return }
        let list = self.activeModules.filter({ $0.config.hasSummary })
        
        if list.isEmpty {
            self.view.subviews.forEach({ $0.removeFromSuperview() })
            self.view.addSubview(AppIcon())
            self.view.setFrameSize(NSSize(width: AppIcon.size.width, height: self.view.frame.height))
            self.menuBarItem?.length = AppIcon.size.width
            self.menuBarItem?.button?.toolTip = localizedString("Combined modules")
            self.menuBarItem?.button?.setAccessibilityLabel(localizedString("Combined modules"))
            return
        }
        
        if self.summary.superview == nil {
            self.view.subviews.forEach({ $0.removeFromSuperview() })
            self.view.addSubview(self.summary)
        }
        
        self.summary.update(list)
        self.view.setFrameSize(self.summary.frame.size)
        self.menuBarItem?.length = self.summary.frame.width
        
        self.menuBarItem?.button?.toolTip = self.summary.toolTip
        self.menuBarItem?.button?.setAccessibilityLabel(self.summary.toolTip)
    }
    
    @objc private func listenForReadings() {
        guard self.status, CombinedModulesWidget.current == .readouts else { return }
        self.updateReadouts()
    }
    
    /// One narrow item with the chosen readings stacked two to a column.
    private func updateReadouts() {
        guard self.menuBarItem != nil else { return }
        let content = self.readoutContent()
        
        if content.isEmpty {
            if !(self.view.subviews.first is AppIcon) {
                self.view.subviews.forEach({ $0.removeFromSuperview() })
                self.view.addSubview(AppIcon())
            }
            self.view.setFrameSize(NSSize(width: AppIcon.size.width, height: self.view.frame.height))
            self.menuBarItem?.length = AppIcon.size.width
            self.menuBarItem?.button?.toolTip = localizedString("Combined modules")
            self.menuBarItem?.button?.setAccessibilityLabel(localizedString("Combined modules"))
            return
        }
        
        if self.readouts.superview == nil {
            self.view.subviews.forEach({ $0.removeFromSuperview() })
            self.view.addSubview(self.readouts)
        }
        self.readouts.update(content)
        self.view.setFrameSize(self.readouts.frame.size)
        if self.menuBarItem?.length != self.readouts.frame.width {
            self.menuBarItem?.length = self.readouts.frame.width
        }
        self.menuBarItem?.button?.toolTip = content.description
        self.menuBarItem?.button?.setAccessibilityLabel(content.description)
    }
    
    /// The two lines the person arranged in Settings, each reading written the way it reads best on its own.
    private func readoutContent() -> CombinedReadoutsWidget.Content {
        var content = CombinedReadoutsWidget.Content()
        var spoken: [String] = []
        content.lines = [CombinedReading.top, CombinedReading.bottom].compactMap { readings in
            let parts = readings.compactMap { self.readoutPart($0) }
            guard !parts.isEmpty else { return nil }
            spoken += parts.map { $0.spoken }
            var segments: [CombinedReadoutsWidget.Segment] = []
            var template: [CombinedReadoutsWidget.Segment] = []
            for (i, part) in parts.enumerated() {
                if i > 0 {
                    segments.append(.init(text: "   "))
                    template.append(.init(text: "   "))
                }
                segments += part.segments
                template += part.template
            }
            return CombinedReadoutsWidget.Line(segments: segments, template: template)
        }
        content.showsIcon = CombinedReading.showsIcon
        content.description = spoken.joined(separator: "\n")
        return content
    }
    
    /// The reading as it would show in the menu bar, without its name, such as 48°C or 18%.
    internal func currentValue(_ reading: CombinedReading) -> String? {
        self.readoutPart(reading)?.segments.filter({ !$0.isLabel }).map({ $0.text }).joined()
    }
    
    private func readoutPart(_ reading: CombinedReading) -> (segments: [CombinedReadoutsWidget.Segment], template: [CombinedReadoutsWidget.Segment], spoken: String)? {
        let enabled = modules.filter { $0.enabled }
        let sections = enabled.flatMap { $0.combinedSections }
        
        switch reading {
        case .cpuTemperature, .gpuTemperature:
            guard let source = sections.compactMap({ $0 as? CombinedTemperatures_p }).first,
                  let entry = source.moduleTemperatures[reading == .cpuTemperature ? .CPU : .GPU] else { return nil }
            // The temperature card only colours a reading once it runs hot.
            let warning = entry.color == .secondaryLabelColor ? nil : entry.color
            // Named and with its unit like the usage readings, so CPU 48°C sits beside CPU 14%.
            // The unit follows the Temperature setting. Room is kept for two digits; the item widens past 99°.
            let widest = temperature(99)
            let text = entry.text
            let label = CombinedReadoutsWidget.Segment(text: "\(reading.label) ", isLabel: true)
            return ([label, .init(text: text, warning: warning)], [label, .init(text: widest)], "\(localizedString(reading.name)): \(text)")
        case .batteryTemperature:
            guard let battery = enabled.first(where: { $0.moduleType == .battery }),
                  let value = battery.temperature, value.isFinite, value > 0 else { return nil }
            // A battery is kept below about 45°C, so it warns well before a chip would.
            let warning: NSColor? = value >= 45 ? .systemRed : value >= 40 ? .systemOrange : nil
            let text = temperature(value)
            let label = CombinedReadoutsWidget.Segment(text: "\(reading.label) ", isLabel: true)
            return ([label, .init(text: text, warning: warning)], [label, .init(text: temperature(99))], "\(localizedString(reading.name)): \(text)")
        case .fan:
            guard self.hasFans, let fans = sections.first(where: { $0.sectionTitle == "Fans" }) else { return nil }
            let value = fans.sectionValue
            let text = value.hasPrefix("0 ") ? localizedString("Fans off") : value.replacingOccurrences(of: "RPM", with: "rpm")
            return ([.init(text: text)], [.init(text: "9.9k rpm")], "\(localizedString(reading.name)): \(text)")
        case .cpu, .gpu, .ram, .disk, .battery:
            guard let type = reading.module, enabled.contains(where: { $0.moduleType == type }),
                  let value = self.summaryValues[type], value.isFinite else { return nil }
            let level = min(max(value, 0), 1)
            let critical = type == .battery ? level < 0.1 : level > 0.9
            let text = "\(Int((level * 100).rounded()))%"
            let label = CombinedReadoutsWidget.Segment(text: "\(reading.label) ", isLabel: true)
            return ([label, .init(text: text, warning: critical ? .systemRed : nil)], [label, .init(text: "99%")], "\(localizedString(reading.name)): \(text)")
        }
    }
    
    // call when popup appear/disappear
    private func visibilityCallback(_ state: Bool) {}
    
    @objc private func handleClick() {
        if CombinedModulesWidget.current != .widgets || self.combinedModulesPopup {
            self.togglePopup()
        } else {
            self.openModulePopup()
        }
    }
    
    private func handleAlternateClick(_ event: NSEvent) -> NSEvent? {
        guard let window = self.menuBarItem?.button?.window, event.window == window,
              CombinedModulesWidget.current == .widgets, self.combinedModulesAlternateDetails else { return event }
        
        let flags = CGEventSource.flagsState(.combinedSessionState)
        guard flags.isDisjoint(with: [.maskControl, .maskCommand]) else { return event }
        
        let keys = self.combinedModulesModifierKeys
        let matches = !keys.isEmpty && keys.allSatisfy { key in
            switch key {
            case 60: return flags.contains(.maskShift)
            case 58: return flags.contains(.maskAlternate)
            default: return false
            }
        }
        guard matches else { return event }
        
        if self.combinedModulesPopup {
            self.openModulePopup()
        } else {
            self.togglePopup()
        }
        return nil
    }
    
    private func openModulePopup() {
        guard let window = self.menuBarItem?.button?.window else { return }
        let location = self.view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let visibleModules = self.activeModules.filter({ !$0.menuBar.activeWidgets.isEmpty })
        guard let module = visibleModules.last(where: { $0.menuBar.view.frame.minX <= location.x }) ?? visibleModules.first else { return }
        
        var userInfo: [String: Any] = [
            "module": module.name,
            "origin": window.frame.origin,
            "center": window.frame.width/2
        ]
        let widgetLocation = module.menuBar.view.convert(location, from: self.view)
        let widgets = module.menuBar.activeWidgets
        if let widget = widgets.last(where: { $0.item.frame.minX <= widgetLocation.x }) ?? widgets.first {
            userInfo["widget"] = widget.type
        }
        NotificationCenter.default.post(name: .togglePopup, object: nil, userInfo: userInfo)
    }
    
    /// Opens a module's full popup next to the combined one, the way a fly-out would.
    private func openDetails(_ module: String) {
        guard let popup = self.popup, popup.isVisible else { return }
        let width = Constants.Popup.width + Constants.Popup.margins * 2
        let screen = popup.screen ?? NSScreen.main
        var x = popup.frame.minX - width - 6
        if let screen, x < screen.frame.minX {
            x = popup.frame.maxX + 6
        }
        NotificationCenter.default.post(name: .togglePopup, object: nil, userInfo: [
            "module": module,
            "origin": CGPoint(x: x + width / 2, y: popup.frame.maxY + 3),
            "center": CGFloat(0)
        ])
    }
    
    /// The combined popup stays while one of its detail popups has the focus, and closes with them.
    @objc private func popupResignedKey(_ notification: Notification) {
        guard notification.object is PopupWindow else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let popup = self.popup, popup.isVisible, !(NSApp.keyWindow is PopupWindow) else { return }
            popup.dismissIfUnlocked()
        }
    }
    
    private func togglePopup() {
        guard let item = self.menuBarItem, let window = item.button?.window else { return }
        
        if self.popup == nil {
            let view = Popup(summary: self.summaryValues)
            view.openDetails = { [weak self] module in self?.openDetails(module) }
            self.popupView = view
            let popup = PopupWindow(title: "purestat.", module: .combined, view: view) { _ in }
            if CombinedLayout.current != .classic {
                popup.useSystemStyle()
            }
            popup.staysOpenBesidePopups = true
            NotificationCenter.default.addObserver(self, selector: #selector(self.popupResignedKey), name: NSWindow.didResignKeyNotification, object: nil)
            self.popup = popup
        }
        guard let popup = self.popup else { return }
        
        if !popup.occlusionState.contains(.visible) {
            popup.contentView?.invalidateIntrinsicContentSize()
            
            let windowCenter = popup.contentView!.intrinsicContentSize.width / 2
            var x = window.frame.origin.x - windowCenter + window.frame.width/2
            let y = window.frame.origin.y - popup.contentView!.intrinsicContentSize.height - 3
            
            let buttonPoint = NSPoint(x: window.frame.midX, y: window.frame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(buttonPoint) }) ?? NSScreen.main {
                if x + popup.contentView!.intrinsicContentSize.width > screen.frame.maxX {
                    x = screen.frame.maxX - popup.contentView!.intrinsicContentSize.width - 3
                }
                if x < screen.frame.minX {
                    x = screen.frame.minX + 3
                }
            }
            
            popup.show(at: NSPoint(x: x, y: y))
        } else {
            popup.setIsVisible(false)
        }
    }
    
    @objc private func listenForStateChange(_ notification: Notification) {
        guard notification.userInfo?["module"] == nil else { return }
        
        if notification.name == .toggleOneView, self.status, CombinedModulesWidget.current == .readouts {
            CombinedReading.turnOnSources()
        }

        if self.status {
            self.enable()
        } else {
            self.disable()
        }
    }
    
    @objc private func listenForModuleRearrrange() {
        self.recalculate()
    }
}

private class CombinedSummaryWidget: NSView {
    private var values: [(ModuleType, Double?)] = []
    
    private var color: NSColor { self.isDarkMode ? .white : .black }
    
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        
        switch CombinedModulesWidget.current {
        case .rings: self.drawRings()
        case .dial: self.drawDial()
        default: self.drawBars()
        }
    }
    
    private func color(for value: Double?, moduleType: ModuleType) -> NSColor {
        guard let value else { return self.color }
        return (moduleType == .battery ? value < 0.1 : value > 0.9) ? .systemRed : self.color
    }
    
    private func drawBars() {
        let height: CGFloat = min(16, self.bounds.height - 4)
        let width = CGFloat(self.values.count) * 6 - 2
        let origin = ((self.bounds.width - width) / 2).rounded()
        let y = ((self.bounds.height - height) / 2).rounded()
        
        for (i, (module, value)) in self.values.enumerated() {
            let color = self.color(for: value, moduleType: module)
            let rect = NSRect(x: origin + CGFloat(i) * 6, y: y, width: 4, height: height)
            let track = NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1)
            color.withAlphaComponent(0.25).setFill()
            track.fill()
            
            if let value, value > 0 {
                let fill = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: height * CGFloat(value))
                NSGraphicsContext.saveGraphicsState()
                track.addClip()
                color.setFill()
                NSBezierPath(rect: fill).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
    
    private func drawRings() {
        guard !self.values.isEmpty else { return }
        let diameter = min(20, self.bounds.height - 2)
        let spacing = min(3, diameter / (CGFloat(self.values.count) * 2))
        let lineWidth = spacing - 0.5
        let center = NSPoint(x: self.bounds.midX, y: self.bounds.midY)
        
        for (i, (module, value)) in self.values.enumerated() {
            let color = self.color(for: value, moduleType: module)
            let radius = (diameter - lineWidth) / 2 - CGFloat(i) * spacing
            let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            track.lineWidth = lineWidth
            color.withAlphaComponent(0.25).setStroke()
            track.stroke()
            
            if let value, value > 0 {
                color.setStroke()
                if value == 1 {
                    track.stroke()
                } else {
                    let fill = NSBezierPath()
                    fill.lineWidth = lineWidth
                    fill.lineCapStyle = .round
                    fill.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - CGFloat(value) * 360, clockwise: true)
                    fill.stroke()
                }
            }
        }
    }
    
    private func drawDial() {
        guard !self.values.isEmpty else { return }
        let lineWidth: CGFloat = 2.5
        let radius = (min(20, self.bounds.height - 2) - lineWidth) / 2
        let center = NSPoint(x: self.bounds.midX, y: self.bounds.midY)
        let segment = 360 / CGFloat(self.values.count)
        let gap: CGFloat = self.values.count > 1 ? 32 : 0
        
        for (i, (module, value)) in self.values.enumerated() {
            let color = self.color(for: value, moduleType: module)
            let start = 90 - CGFloat(i) * segment - gap / 2
            let length = segment - gap
            let track = NSBezierPath()
            track.lineWidth = lineWidth
            track.lineCapStyle = .round
            track.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: start - length, clockwise: true)
            color.withAlphaComponent(0.25).setStroke()
            track.stroke()
            
            if let value, value > 0 {
                let fill = NSBezierPath()
                fill.lineWidth = lineWidth
                fill.lineCapStyle = .round
                fill.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: start - length * CGFloat(value), clockwise: true)
                color.setStroke()
                fill.stroke()
            }
        }
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }
    
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    
    fileprivate func setValue(for module: ModuleType, with value: Double?) {
        let value = value.flatMap({ $0.isFinite ? min(max($0, 0), 1) : nil })
        if let index = self.values.firstIndex(where: { $0.0 == module }) {
            self.values[index].1 = value
        } else {
            self.values.append((module, value))
        }
    }
    
    fileprivate func update(_ list: [Module]) {
        self.values = list.map { module in
            (module.moduleType, self.values.first(where: { $0.0 == module.moduleType })?.1)
        }
        let width: CGFloat = CombinedModulesWidget.current == .bars ? max(22, CGFloat(self.values.count) * 6 + 2) : 22
        self.setFrameSize(NSSize(width: width, height: Constants.Widget.height))
        self.toolTip = list.map { module in
            let value = self.values.first(where: { $0.0 == module.moduleType })?.1.map({ "\(Int($0 * 100))%" }) ?? localizedString("Unknown")
            return "\(localizedString(module.name)): \(value)"
        }.joined(separator: "\n")
        self.needsDisplay = true
    }
}

/// A reading the stacked menu bar item can show.
internal enum CombinedReading: String, CaseIterable {
    case cpuTemperature
    case gpuTemperature
    case batteryTemperature
    case fan
    case cpu
    case gpu
    case ram
    case disk
    case battery
    
    /// Past three a line gets wider than the room a single menu bar item should take.
    static let perLine = 3
    
    static var top: [CombinedReading] {
        get { self.load("CombinedModules_readingsTop", fallback: [.cpuTemperature, .gpuTemperature]) }
        set { Store.shared.set(key: "CombinedModules_readingsTop", value: newValue.map { $0.rawValue }.joined(separator: ",")) }
    }
    static var bottom: [CombinedReading] {
        get { self.load("CombinedModules_readingsBottom", fallback: [.fan]) }
        set { Store.shared.set(key: "CombinedModules_readingsBottom", value: newValue.map { $0.rawValue }.joined(separator: ",")) }
    }
    static var showsIcon: Bool {
        get { Store.shared.bool(key: "CombinedModules_readingsIcon", defaultValue: true) }
        set { Store.shared.set(key: "CombinedModules_readingsIcon", value: newValue) }
    }
    
    private static func load(_ key: String, fallback: [CombinedReading]) -> [CombinedReading] {
        let stored = Store.shared.string(key: key, defaultValue: fallback.map { $0.rawValue }.joined(separator: ","))
        return stored.split(separator: ",").compactMap { CombinedReading(rawValue: String($0)) }
    }
    
    var shortName: String {
        switch self {
        case .cpuTemperature: return "CPU temp"
        case .gpuTemperature: return "GPU temp"
        case .batteryTemperature: return "Battery temp"
        case .fan: return "Fans"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .ram: return "Memory"
        case .disk: return "Disk"
        case .battery: return "Battery"
        }
    }
    
    var name: String {
        switch self {
        case .cpuTemperature: return "CPU temperature"
        case .gpuTemperature: return "GPU temperature"
        case .batteryTemperature: return "Battery temperature"
        case .fan: return "Fan speed"
        case .cpu: return "CPU usage"
        case .gpu: return "GPU usage"
        case .ram: return "Memory usage"
        case .disk: return "Disk usage"
        case .battery: return "Battery level"
        }
    }
    
    var label: String {
        switch self {
        case .cpuTemperature, .cpu: return "CPU"
        case .gpuTemperature, .gpu: return "GPU"
        case .fan: return "FAN"
        case .ram: return "MEM"
        case .disk: return "SSD"
        case .battery, .batteryTemperature: return "BAT"
        }
    }
    
    /// The widest value it can show, so the item keeps its width as numbers change.
    var template: String {
        switch self {
        case .cpuTemperature, .gpuTemperature, .batteryTemperature: return "100°"
        case .fan: return "9.9k"
        default: return "100%"
        }
    }
    
    var module: ModuleType? {
        switch self {
        case .cpu: return .CPU
        case .gpu: return .GPU
        case .ram: return .RAM
        case .disk: return .disk
        case .battery, .batteryTemperature: return .battery
        default: return nil
        }
    }
    
    /// The module the reading comes from; temperatures and fans come from the sensors.
    var source: Module? {
        let type = self.module ?? .sensors
        return modules.first { $0.moduleType == type }
    }
    
    /// A reading shows only while its module is on.
    var isAvailable: Bool { self.source?.enabled ?? false }
    
    /// Turns on the module a reading comes from, as choosing the reading asks for it.
    func turnOnSource() {
        // While paused every module is off on purpose, and turning one on would resume.
        guard let source = self.source, source.available, !source.enabled,
              !Store.shared.bool(key: "pause", defaultValue: false) else { return }
        NotificationCenter.default.post(name: .toggleModule, object: nil, userInfo: ["module": source.name, "state": true])
    }
    
    /// Turns on every module the chosen readings need, so the item is never empty because of a module that is off.
    static func turnOnSources() {
        (self.top + self.bottom).forEach { $0.turnOnSource() }
    }
}

/// One or two lines of readings beside an optional thermometer, the way a narrow menu bar item stays readable.
internal final class CombinedReadoutsWidget: NSView {
    struct Segment: Equatable {
        let text: String
        var warning: NSColor? = nil
        /// A name before a value, such as CPU in "CPU 28%", drawn lighter than the value.
        var isLabel: Bool = false
    }
    
    struct Line: Equatable {
        let segments: [Segment]
        /// The line with its usual widest values, so the item keeps its width as numbers change.
        let template: [Segment]
    }
    
    struct Content: Equatable {
        var lines: [Line] = []
        var showsIcon: Bool = false
        var description: String = ""
        var isEmpty: Bool { self.lines.isEmpty }
    }
    
    private var content = Content()
    private var textWidth: CGFloat = 0
    
    private let iconWidth: CGFloat = 9
    private let iconGap: CGFloat = 5
    private let inset: CGFloat = 2
    
    private var textColor: NSColor { self.isDarkMode ? .white : .black }
    /// Two lines share the height; one line alone gets a larger size.
    private var fontSize: CGFloat { self.content.lines.count > 1 ? 10.5 : 12.5 }
    
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }
    
    func update(_ content: Content) {
        guard content != self.content else { return }
        let iconChanged = content.showsIcon != self.content.showsIcon
        self.content = content
        // Only a value past its usual width, such as 100%, widens the item, and only while it lasts.
        let width = ceil(content.lines.map { max(self.string($0.template).size().width, self.string($0.segments).size().width) }.max() ?? 0)
        if width != self.textWidth || iconChanged {
            self.textWidth = width
            let icon = content.showsIcon ? self.iconWidth + self.iconGap : 0
            self.setFrameSize(NSSize(width: self.inset * 2 + icon + self.textWidth, height: Constants.Widget.height))
        }
        self.needsDisplay = true
    }
    
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        var x = self.inset
        
        if self.content.showsIcon, let symbol = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)) {
            let tinted = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                self.textColor.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let height = min(17, self.bounds.height - 4)
            let width = height * symbol.size.width / symbol.size.height
            tinted.draw(in: NSRect(x: x + (self.iconWidth - width) / 2, y: ((self.bounds.height - height) / 2).rounded(), width: width, height: height))
            x += self.iconWidth + self.iconGap
        }
        
        let middle = (self.bounds.height / 2).rounded()
        let lineHeight: CGFloat = 11
        let ys: [CGFloat] = self.content.lines.count > 1
            ? [middle - 1, middle - lineHeight - 1]
            : [middle - (self.fontSize + 3) / 2]
        for (line, y) in zip(self.content.lines, ys) {
            self.string(line.segments).draw(at: NSPoint(x: x, y: y))
        }
    }
    
    private func string(_ segments: [Segment]) -> NSAttributedString {
        let value = NSFont.monospacedDigitSystemFont(ofSize: self.fontSize, weight: .medium)
        let label = NSFont.systemFont(ofSize: self.fontSize, weight: .regular)
        let result = NSMutableAttributedString()
        segments.forEach { segment in
            let color = segment.isLabel ? self.textColor.withAlphaComponent(0.65) : (segment.warning ?? self.textColor)
            result.append(NSAttributedString(string: segment.text, attributes: [.font: segment.isLabel ? label : value, .foregroundColor: color]))
        }
        return result
    }
}

private class SeparatorLineView: NSView {
    override var wantsUpdateLayer: Bool { true }
    
    override init(frame: NSRect) {
        super.init(frame: frame)
        self.wantsLayer = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateLayer() {
        self.layer?.backgroundColor = (self.isDarkMode ? NSColor.white : NSColor.black).cgColor
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }
}

internal extension Notification.Name {
    static let combinedLayout = Notification.Name("combinedLayout")
}

/// How the combined popup is laid out.
internal enum CombinedLayout: String {
    /// Fans and temperatures first, then one compact card of usage bars.
    case cards
    /// One short line per module; the selected line opens its details beside the list.
    case list
    /// Every module's section, one under the other.
    case classic
    
    static let all: [KeyValue_t] = [
        KeyValue_t(key: CombinedLayout.cards.rawValue, value: "Cards"),
        KeyValue_t(key: CombinedLayout.list.rawValue, value: "List with details"),
        KeyValue_t(key: CombinedLayout.classic.rawValue, value: "Classic")
    ]
    
    static var current: CombinedLayout {
        get { CombinedLayout(rawValue: Store.shared.string(key: "CombinedModules_layout", defaultValue: CombinedLayout.cards.rawValue)) ?? .cards }
        set { Store.shared.set(key: "CombinedModules_layout", value: newValue.rawValue) }
    }
}

private final class CombinedClick: NSClickGestureRecognizer {
    var module: String = ""
}

private func combinedColor(_ type: ModuleType) -> NSColor {
    switch type {
    case .CPU: return .systemBlue
    case .GPU: return .systemPurple
    case .RAM: return .systemOrange
    case .sensors: return .systemPink
    case .network: return .systemTeal
    case .battery: return .systemGreen
    default: return .systemGray
    }
}

private func combinedSymbol(_ type: ModuleType) -> String {
    switch type {
    case .CPU: return "cpu.fill"
    case .GPU: return "square.stack.3d.up.fill"
    case .RAM: return "memorychip.fill"
    case .disk: return "internaldrive.fill"
    case .sensors: return "sensor.fill"
    case .network: return "arrow.up.arrow.down"
    case .battery: return "battery.100percent"
    case .bluetooth: return "wave.3.right"
    case .clock: return "clock.fill"
    default: return "square.grid.2x2.fill"
    }
}

/// Usage bars share one colour and change it only as a warning, as the system's level indicators do.
private func combinedLevelColor(_ type: ModuleType, _ value: Double) -> NSColor {
    if type == .battery {
        return value <= 0.1 ? .systemRed : value <= 0.2 ? .systemOrange : .systemGreen
    }
    return value >= 0.95 ? .systemRed : value >= 0.85 ? .systemOrange : .controlAccentColor
}

/// A filled symbol on a coloured rounded square, as in System Settings.
private final class CombinedIcon: NSView {
    private let symbol: String
    private let color: NSColor
    
    init(symbol: String, color: NSColor) {
        self.symbol = symbol
        self.color = color
        super.init(frame: .zero)
        self.widthAnchor.constraint(equalToConstant: 22).isActive = true
        self.heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: self.bounds, xRadius: 5.5, yRadius: 5.5)
        let top = self.color.blended(withFraction: 0.22, of: .white) ?? self.color
        NSGradient(starting: top, ending: self.color)?.draw(in: shape, angle: -90)
        
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium).applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        guard let image = NSImage(systemSymbolName: self.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        let size = image.size
        image.draw(in: NSRect(x: (self.bounds.width - size.width) / 2, y: (self.bounds.height - size.height) / 2, width: size.width, height: size.height))
    }
}

private final class CombinedBar: NSView {
    var fraction: Double = 0 { didSet { self.needsDisplay = true } }
    var color: NSColor = .controlAccentColor
    
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 4) }
    
    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: (self.bounds.height - 4) / 2, width: self.bounds.width, height: 4)
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let share = min(max(self.fraction, 0), 1)
        guard share > 0 else { return }
        var fill = track
        fill.size.width = max(4, track.width * share)
        self.color.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
    }
}

/// A line that opens something when clicked: highlights under the pointer and shows a chevron.
private final class CombinedLink: NSView {
    private let action: () -> Void
    private let highlight = CALayer()
    
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.highlight.frame = self.bounds.insetBy(dx: -6, dy: 0)
        CATransaction.commit()
    }
    
    init(content: NSView, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        self.wantsLayer = true
        self.highlight.cornerRadius = 5
        self.highlight.backgroundColor = NSColor.clear.cgColor
        self.layer?.addSublayer(self.highlight)
        
        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Show details")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        
        let row = NSStackView(views: [content, chevron])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            row.topAnchor.constraint(equalTo: self.topAnchor),
            row.bottomAnchor.constraint(equalTo: self.bottomAnchor)
        ])
        self.toolTip = "Show details"
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        self.trackingAreas.forEach { self.removeTrackingArea($0) }
        self.addTrackingArea(NSTrackingArea(rect: self.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    
    override func mouseEntered(with event: NSEvent) {
        self.highlight.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }
    
    override func mouseExited(with event: NSEvent) {
        self.highlight.backgroundColor = NSColor.clear.cgColor
    }
    
    override func mouseDown(with event: NSEvent) {
        self.action()
    }
}

private final class CombinedCard: NSStackView {
    init() {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .width
        self.spacing = 6
        self.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        self.wantsLayer = true
        self.layer?.cornerRadius = BentoBox.radius
        self.layer?.cornerCurve = .continuous
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private var hovered = false { didSet { if oldValue != self.hovered { self.needsDisplay = true } } }
    
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        self.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(self.hovered ? 0.11 : 0.06).cgColor
    }
    
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        self.trackingAreas.forEach { self.removeTrackingArea($0) }
        self.addTrackingArea(NSTrackingArea(rect: self.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    
    override func mouseEntered(with event: NSEvent) { self.hovered = true }
    override func mouseExited(with event: NSEvent) { self.hovered = false }
}

/// One line of the list layout.
private final class CombinedRow: NSView {
    let id: String
    private let select: (String) -> Void
    private let titleField = LabelField("")
    private let detailField = LabelField("")
    private let valueField = LabelField("")
    
    var isSelected: Bool = false {
        didSet {
            self.layer?.backgroundColor = self.isSelected ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
            self.titleField.textColor = self.isSelected ? .white : .labelColor
            self.valueField.textColor = self.isSelected ? .white : .secondaryLabelColor
            self.detailField.textColor = self.isSelected ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
        }
    }
    
    init(id: String, title: String, symbol: String, color: NSColor, select: @escaping (String) -> Void) {
        self.id = id
        self.select = select
        super.init(frame: .zero)
        self.wantsLayer = true
        self.layer?.cornerRadius = 6
        
        let badge = CombinedIcon(symbol: symbol, color: color)
        
        self.titleField.stringValue = title
        self.titleField.font = NSFont.systemFont(ofSize: 13)
        self.titleField.textColor = .labelColor
        self.detailField.font = NSFont.systemFont(ofSize: 11)
        self.detailField.lineBreakMode = .byTruncatingTail
        self.detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [self.titleField, self.detailField])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        
        self.valueField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        self.valueField.textColor = .secondaryLabelColor
        self.valueField.alignment = .right
        self.valueField.setContentHuggingPriority(.required, for: .horizontal)
        self.valueField.setContentCompressionResistancePriority(.required, for: .horizontal)
        
        let row = NSStackView(views: [badge, text, NSView(), self.valueField])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            row.topAnchor.constraint(equalTo: self.topAnchor),
            row.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            self.heightAnchor.constraint(equalToConstant: 36)
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func set(value: String, detail: String) {
        self.valueField.stringValue = value
        self.detailField.stringValue = detail
        self.detailField.isHidden = detail.isEmpty
    }
    
    override func mouseDown(with event: NSEvent) {
        self.select(self.id)
    }
}

private class Popup: NSStackView, Popup_p, NSGestureRecognizerDelegate {
    fileprivate var keyboardShortcut: [UInt16] = []
    fileprivate var sizeCallback: ((NSSize) -> Void)? = nil
    /// Asks for a module's full popup, by module name.
    fileprivate var openDetails: (String) -> Void = { _ in }
    
    /// Makes a whole card open a module's details, leaving the controls inside it alone.
    private func link(_ view: NSView, to module: String) {
        view.gestureRecognizers.forEach { view.removeGestureRecognizer($0) }
        let click = CombinedClick(target: self, action: #selector(self.cardClicked))
        click.module = module
        click.delegate = self
        click.delaysPrimaryMouseButtonEvents = false
        view.addGestureRecognizer(click)
        view.toolTip = "Click for details"
    }
    
    @objc private func cardClicked(_ sender: CombinedClick) {
        self.openDetails(sender.module)
    }
    
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard let view = gestureRecognizer.view, let hit = view.hitTest(view.superview?.convert(event.locationInWindow, from: nil) ?? .zero) else { return true }
        return !(hit is NSControl) || hit is NSTextField
    }
    
    private var summary: [ModuleType: Double] = [:]
    private var bars: [ModuleType: (bar: BentoBar, value: NSTextField)] = [:]
    private var tiles: [ModuleType: BentoTile] = [:]
    private var rows: [String: CombinedRow] = [:]
    private var rowModules: [ModuleType: String] = [:]
    private var details: [String: NSView] = [:]
    private var listModules: [String: Module] = [:]
    private var sections: [CombinedSection_p] = []
    /// The list layout's details pane: the selected module's full popup, scrolled.
    private var detailScroll: NSScrollView? = nil
    private let detailGutter: CGFloat = 12
    /// The module whose popup content is in the details pane.
    private var lent: Module? = nil
    private var showing: Bool = false
    
    private let listWidth: CGFloat = 216
    private let gap: CGFloat = 8
    
    private var selected: String {
        get { Store.shared.string(key: "CombinedModules_selected", defaultValue: "") }
        set { Store.shared.set(key: "CombinedModules_selected", value: newValue) }
    }
    
    init(summary: [ModuleType: Double]) {
        self.keyboardShortcut = Store.shared.array(key: "CombinedModules_popup_keyboardShortcut", defaultValue: []) as? [UInt16] ?? []
        self.summary = summary
        
        super.init(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        
        self.orientation = .vertical
        self.distribution = .fill
        self.alignment = .width
        
        self.reinit()
        
        NotificationCenter.default.addObserver(self, selector: #selector(self.reinit), name: .toggleModule, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.reinit), name: .combinedLayout, object: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    fileprivate func settings() -> NSView? { return nil }
    fileprivate func appear() {
        self.showing = true
        if self.detailScroll != nil {
            self.select(self.selected)
        }
        self.refreshValues()
        self.remeasure()
    }
    fileprivate func disappear() {
        self.showing = false
        self.returnLent()
    }
    
    private func returnLent() {
        self.lent?.returnPopup()
        self.lent = nil
    }
    fileprivate func setKeyboardShortcut(_ binding: [UInt16]) {
        self.keyboardShortcut = binding
        Store.shared.set(key: "CombinedModules_popup_keyboardShortcut", value: binding)
    }
    
    /// Follows content whose height changed, such as a status line that now needs two lines.
    private func remeasure() {
        self.layoutSubtreeIfNeeded()
        let height = self.fittingSize.height
        guard height > 0, abs(height - self.frame.height) > 0.5 else { return }
        self.setFrameSize(NSSize(width: self.frame.width, height: height))
        self.sizeCallback?(self.frame.size)
    }
    
    fileprivate func setSummary(_ module: ModuleType, _ value: Double?) {
        self.summary[module] = value
        guard self.window?.isVisible ?? false else { return }
        self.showSummary(module)
    }
    
    private func percent(_ module: ModuleType) -> String {
        self.summary[module].map { "\(Int(($0 * 100).rounded()))%" } ?? ""
    }
    
    private func showSummary(_ module: ModuleType) {
        if let row = self.bars[module] {
            row.bar.color = combinedLevelColor(module, self.summary[module] ?? 0)
            row.bar.fraction = self.summary[module] ?? 0
            row.value.stringValue = self.percent(module)
        }
        if let id = self.rowModules[module] {
            self.rows[id]?.set(value: self.percent(module), detail: "")
        }
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        self.refreshValues()
    }
    
    private func refreshValues() {
        self.summary.keys.forEach { self.showSummary($0) }
        self.sections.forEach { self.showSection($0) }
        self.showTemperatures()
    }
    
    /// Each usage tile carries the temperature that belongs to it.
    private func showTemperatures() {
        guard !self.tiles.isEmpty, let source = self.sections.compactMap({ $0 as? CombinedTemperatures_p }).first else { return }
        let readings = source.moduleTemperatures
        self.tiles.forEach { type, tile in
            tile.setNote(readings[type]?.text, color: readings[type]?.color ?? .secondaryLabelColor)
        }
    }
    
    private func showSection(_ section: CombinedSection_p) {
        self.rows["section:\(section.sectionTitle)"]?.set(value: section.sectionValue, detail: section.sectionDetail)
    }
    
    @objc private func reinit() {
        self.returnLent()
        self.detailScroll = nil
        self.listModules = [:]
        self.subviews.forEach({ $0.removeFromSuperview() })
        self.sections.forEach { $0.sectionChanged = nil }
        self.sections.forEach { ($0 as? CombinedTemperatures_p)?.temperaturesChanged = nil }
        self.bars = [:]
        self.tiles = [:]
        self.rows = [:]
        self.rowModules = [:]
        self.details = [:]
        
        let layout = CombinedLayout.current
        let enabled = modules.filter({ $0.enabled })
        let withPortal = enabled.filter({ $0.portal != nil })
        self.sections = enabled.flatMap({ $0.combinedSections })
        self.sections.forEach { section in
            section.showsDetail = layout == .list
            section.sectionChanged = { [weak self, weak section] in
                guard let self, let section, self.window?.isVisible ?? false else { return }
                self.showSection(section)
                self.remeasure()
            }
        }
        
        var width = Constants.Popup.width
        switch layout {
        case .classic:
            self.spacing = Constants.Popup.spacing*3
            self.sections.forEach { self.add($0) }
            withPortal.forEach { m in
                if let p = m.portal { self.add(p) }
            }
        case .cards:
            self.spacing = 8
            let usage = enabled.filter({ $0.config.hasSummary })
            self.sections.forEach { section in
                // With usage tiles on show, the temperatures sit on those and need no tiles of their own.
                if let temperatures = section as? CombinedTemperatures_p, !usage.isEmpty {
                    temperatures.temperaturesChanged = { [weak self] in
                        guard let self, self.window?.isVisible ?? false else { return }
                        self.showTemperatures()
                    }
                    return
                }
                self.add(section)
                // Fans has its own controls; temperature opens the full sensor list.
                if section.sectionTitle != "Fans" {
                    self.link(section, to: ModuleType.sensors.stringValue)
                }
            }
            if !usage.isEmpty {
                self.add(self.usageCard(usage))
            }
            // Modules with no single percentage (network) keep their own section.
            withPortal.filter({ !$0.config.hasSummary && $0.moduleType != .sensors }).forEach { m in
                guard let p = m.portal else { return }
                let card = CombinedCard()
                card.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
                card.addArrangedSubview(p)
                self.add(card)
                self.link(card, to: m.name)
            }
        case .list:
            self.spacing = 0
            width = Constants.Popup.width + self.detailGutter + self.gap + self.listWidth
            self.add(self.listColumns(withPortal))
        }
        
        self.setFrameSize(NSSize(width: width, height: max(self.frame.height, 10)))
        self.layoutSubtreeIfNeeded()
        let height = self.fittingSize.height
        if height > 0 {
            self.setFrameSize(NSSize(width: width, height: height))
            self.sizeCallback?(self.frame.size)
        }
        self.refreshValues()
    }
    
    private func add(_ view: NSView) {
        self.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
    }
    
    /// Usage as a bento grid: one tile per module, two to a row, with the first tile
    /// taking a whole row when the count is odd.
    private func usageCard(_ list: [Module]) -> NSView {
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .width
        grid.spacing = self.gap
        
        var rest = list
        var groups: [[Module]] = []
        if rest.count % 2 == 1 { groups.append([rest.removeFirst()]) }
        while !rest.isEmpty {
            groups.append(Array(rest.prefix(2)))
            rest.removeFirst(min(2, rest.count))
        }
        groups.forEach { group in
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = self.gap
            group.forEach { m in
                let name = m.name
                let tile = BentoTile(symbol: combinedSymbol(m.moduleType), color: combinedColor(m.moduleType),
                                     title: localizedString(m.name), size: group.count == 1 ? .wide : .regular) { [weak self] in
                    self?.openDetails(name)
                }
                row.addArrangedSubview(tile)
                self.bars[m.moduleType] = (tile.bar, tile.value)
                self.tiles[m.moduleType] = tile
            }
            // Hold the halves equal whatever each tile has to show.
            if let first = row.arrangedSubviews.first {
                row.arrangedSubviews.dropFirst().forEach { $0.widthAnchor.constraint(equalTo: first.widthAnchor).isActive = true }
            }
            grid.addArrangedSubview(row)
        }
        return grid
    }
    
    private func listColumns(_ list: [Module]) -> NSView {
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .width
        column.spacing = 2
        
        let select: (String) -> Void = { [weak self] id in self?.select(id) }
        self.sections.forEach { section in
            let id = "section:\(section.sectionTitle)"
            let fans = section.sectionTitle == "Fans"
            let row = CombinedRow(id: id, title: localizedString(section.sectionTitle), symbol: fans ? "fan.fill" : "thermometer.medium",
                                  color: fans ? .systemCyan : .systemRed, select: select)
            column.addArrangedSubview(row)
            self.rows[id] = row
            
            let box = FlippedStackView()
            box.orientation = .vertical
            box.alignment = .width
            box.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(section)
            self.details[id] = box
        }
        list.forEach { m in
            let row = CombinedRow(id: m.name, title: localizedString(m.name), symbol: combinedSymbol(m.moduleType),
                                  color: combinedColor(m.moduleType), select: select)
            row.set(value: self.percent(m.moduleType), detail: "")
            column.addArrangedSubview(row)
            self.rows[m.name] = row
            self.rowModules[m.moduleType] = m.name
            self.listModules[m.name] = m
        }
        
        // One height whatever is selected: the summary at the top of each popup shows, the rest scrolls.
        let listHeight = CGFloat(column.arrangedSubviews.count) * 38 - 2
        let height = max(480, listHeight)
        
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        // The extra gutter keeps the overlay scroller clear of the right-aligned values.
        scroll.widthAnchor.constraint(equalToConstant: Constants.Popup.width + self.detailGutter).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        self.detailScroll = scroll
        
        column.widthAnchor.constraint(equalToConstant: self.listWidth).isActive = true
        
        let columns = NSStackView(views: [scroll, column])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.spacing = self.gap
        
        let wanted = self.selected
        let known = self.details[wanted] != nil || self.listModules[wanted] != nil
        self.select(known ? wanted : (self.sections.first.map({ "section:\($0.sectionTitle)" }) ?? list.first?.name ?? ""))
        return columns
    }
    
    /// Selects a line of the list layout. A module's popup content is only borrowed while the popup is open,
    /// so its readers do not run in the background.
    private func select(_ id: String) {
        guard let scroll = self.detailScroll else { return }
        let module = self.listModules[id]
        guard module != nil || self.details[id] != nil else { return }
        self.selected = id
        self.rows.forEach { $0.value.isSelected = $0.key == id }
        
        if let lent = self.lent, lent !== module {
            self.returnLent()
        }
        var content: NSView? = self.details[id]
        if let module, self.showing {
            let view = module.lendPopup(reclaimed: { [weak self, weak module] in
                guard let self, let module, self.lent === module else { return }
                // Its own popup was opened, so the summary card stands in until it is selected again.
                self.lent = nil
                if let card = self.summaryCard(module) { self.show(card) }
            })
            if let view {
                self.lent = module
                content = view
            } else {
                content = self.summaryCard(module)
            }
        }
        guard let content, scroll.documentView !== content else { return }
        self.show(content)
    }
    
    private func show(_ content: NSView) {
        guard let scroll = self.detailScroll else { return }
        scroll.documentView = content
        if let popup = content as? PopupWrapper {
            popup.resizeToFitContent()
            popup.scroll(NSPoint(x: 0, y: popup.bounds.height))
        } else {
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                content.widthAnchor.constraint(equalToConstant: Constants.Popup.width)
            ])
        }
    }
    
    /// The module's compact card, for when its full popup is not available here.
    private func summaryCard(_ module: Module) -> NSView? {
        guard let portal = module.portal else { return nil }
        let card = CombinedCard()
        card.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        card.addArrangedSubview(portal)
        let box = FlippedStackView()
        box.orientation = .vertical
        box.alignment = .width
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addArrangedSubview(card)
        return box
    }
}
