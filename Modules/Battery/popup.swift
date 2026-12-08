//
//  popup.swift
//  Battery
//
//  Created by Serhiy Mytrovtsiy on 06/06/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class Popup: PopupWrapper {
    private let chartHistory = BatteryChartData()

    private var dashboardBatteryView: BatteryView? = nil
    private var levelField: NSTextField? = nil
    private var statusField: NSTextField? = nil
    private var powerSummaryField: NSTextField? = nil

    private var powerFlowView: PowerFlowView? = nil
    private var chart: BatteryChartView? = nil

    private var barView: BarChartView? = nil
    private var maxCapacityField: NSTextField? = nil
    private var designedCapacityField: NSTextField? = nil
    private var healthField: NSTextField? = nil
    private var cyclesField: NSTextField? = nil
    private var temperatureField: NSTextField? = nil

    private var powerField: NSTextField? = nil
    private var currentField: NSTextField? = nil
    private var voltageField: NSTextField? = nil
    private var adapterRows: [NSView] = []
    private var adapterRatingField: NSTextField? = nil
    private var adapterPowerField: NSTextField? = nil
    private var adapterVoltageField: NSTextField? = nil
    private var chargingField: NSTextField? = nil

    private var processesView: NSView? = nil
    private var processes: ProcessesView? = nil
    private let processesCache = PopupCache<[TopProcess]>()

    private let usageCache = PopupCache<Battery_Usage>()

    private var numberOfProcesses: Int {
        Store.shared.int(key: "\(self.title)_processes", defaultValue: 8)
    }
    private var processesHeight: CGFloat {
        (Constants.Popup.processHeight*CGFloat(self.numberOfProcesses)) + (self.numberOfProcesses == 0 ? 0 : Constants.Popup.separatorHeight + 22)
    }
    private var timeFormat: String {
        Store.shared.string(key: "\(self.title)_timeFormat", defaultValue: "short")
    }
    private var powerFlowEnabled: Bool {
        get { Store.shared.bool(key: "\(self.title)_powerFlow", defaultValue: true) }
        set { Store.shared.set(key: "\(self.title)_powerFlow", value: newValue) }
    }

    public init(_ module: ModuleType) {
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))

        self.spacing = 0
        self.orientation = .vertical
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadContent() {
        self.addSection(self.initDashboard())
        if self.powerFlowEnabled {
            self.addSection(self.initPowerFlow())
        }
        self.addSection(self.initChart())
        self.addSection(self.initHealth())
        self.addSection(self.initDetails())
        self.addSection(self.initProcesses())

        self.resizeToFitContent()
    }

    public override func unloadContent() {
        self.dashboardBatteryView = nil
        self.levelField = nil
        self.statusField = nil
        self.powerSummaryField = nil
        self.powerFlowView = nil
        self.chart = nil
        self.barView = nil
        self.maxCapacityField = nil
        self.designedCapacityField = nil
        self.healthField = nil
        self.cyclesField = nil
        self.temperatureField = nil
        self.powerField = nil
        self.currentField = nil
        self.voltageField = nil
        self.adapterRows = []
        self.adapterRatingField = nil
        self.adapterPowerField = nil
        self.adapterVoltageField = nil
        self.chargingField = nil
        self.processesView = nil
        self.processes = nil
    }

    public override func appear() {
        self.replay(self.processesCache, render: self.renderProcesses)
        self.replay(self.usageCache, render: self.renderUsage)
        self.chart?.display()
    }

    public override func disappear() {
        self.processes?.setLock(false)
    }

    // MARK: - Views

    private func initDashboard() -> NSView {
        let view: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: Constants.Popup.dashboardHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        view.orientation = .horizontal
        view.alignment = .centerY
        view.distribution = .fillEqually
        view.spacing = Constants.Popup.margins
        view.edgeInsets = .init(top: Constants.Popup.margins, left: Constants.Popup.margins, bottom: Constants.Popup.margins, right: Constants.Popup.margins)

        let batteryView = BatteryView()
        batteryView.heightAnchor.constraint(equalTo: batteryView.widthAnchor, multiplier: 0.85 * 60/130).isActive = true
        self.dashboardBatteryView = batteryView

        let information = NSStackView()
        information.orientation = .vertical
        information.alignment = .centerX
        information.spacing = Constants.Popup.spacing

        let level = NSTextField(labelWithString: "—")
        level.alignment = .center
        level.font = .systemFont(ofSize: 24, weight: .semibold)
        information.addArrangedSubview(level)
        self.levelField = level

        let status = NSTextField(wrappingLabelWithString: localizedString("Unknown"))
        status.alignment = .center
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        information.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: information.widthAnchor).isActive = true
        self.statusField = status

        let summary = NSTextField(labelWithString: "")
        summary.alignment = .center
        summary.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        summary.textColor = .tertiaryLabelColor
        information.addArrangedSubview(summary)
        self.powerSummaryField = summary

        view.addArrangedSubview(batteryView)
        view.addArrangedSubview(information)

        return view
    }

    private func initPowerFlow() -> NSView {
        let flow = PowerFlowView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 104))
        flow.heightAnchor.constraint(equalToConstant: flow.frame.height).isActive = true
        self.powerFlowView = flow
        return self.collapsibleSection("powerFlow", title: localizedString("Power flow"), content: flow)
    }
    
    private func initChart() -> NSView {
        let chart = BatteryChartView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 90), history: self.chartHistory)
        chart.heightAnchor.constraint(equalToConstant: chart.frame.height).isActive = true
        self.chart = chart
        return self.collapsibleSection("history", title: localizedString("Usage history"), content: chart)
    }
    
    private func initHealth() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        view.orientation = .vertical
        view.spacing = 0
        
        let capacity: NSStackView = {
            let rows = NSStackView()
            rows.orientation = .vertical
            rows.spacing = 3
            rows.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0)
            
            let labels = NSStackView()
            labels.orientation = .horizontal
            labels.spacing = 0
            let maxLabel = LabelField(localizedString("Max capacity"), size: 10)
            maxLabel.textColor = .tertiaryLabelColor
            let designedLabel = LabelField(localizedString("Designed capacity"), size: 10)
            designedLabel.textColor = .tertiaryLabelColor
            designedLabel.alignment = .right
            labels.addArrangedSubview(maxLabel)
            labels.addArrangedSubview(NSView())
            labels.addArrangedSubview(designedLabel)
            
            let values = NSStackView()
            values.orientation = .horizontal
            values.spacing = 0
            let maxValue = ValueField("0 mAh", size: 12)
            maxValue.alignment = .natural
            let designedValue = ValueField("0 mAh", size: 12)
            designedValue.alignment = .right
            self.maxCapacityField = maxValue
            self.designedCapacityField = designedValue
            values.addArrangedSubview(maxValue)
            values.addArrangedSubview(NSView())
            values.addArrangedSubview(designedValue)
            
            let bar = BarChartView(size: 5, horizontal: true)
            self.barView = bar
            
            rows.addArrangedSubview(labels)
            rows.addArrangedSubview(values)
            rows.addArrangedSubview(bar)
            labels.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            values.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            
            return rows
        }()
        view.addArrangedSubview(capacity)
        
        self.healthField = popupRow(view, title: "\(localizedString("Health")):", value: "").1
        self.cyclesField = popupRow(view, title: "\(localizedString("Cycles")):", value: "").1
        self.temperatureField = popupRow(view, title: "\(localizedString("Temperature")):", value: "").1
        
        return self.collapsibleSection("health", title: localizedString("Battery health"), content: view)
    }
    
    private func initDetails() -> NSView {
        let body = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        body.orientation = .vertical
        body.spacing = 0
        self.powerField = popupRow(body, title: "\(localizedString("Battery power")):", value: "0 W").1
        self.currentField = popupRow(body, title: "\(localizedString("Battery current")):", value: "0 mA").1
        self.voltageField = popupRow(body, title: "\(localizedString("Battery voltage")):", value: "0 V").1
        
        let rating = popupRow(body, title: "\(localizedString("Charger rating")):", value: "—")
        let input = popupRow(body, title: "\(localizedString("Charger input")):", value: "0 W")
        let voltage = popupRow(body, title: "\(localizedString("Charger voltage")):", value: "0 V")
        let charging = popupRow(body, title: "\(localizedString("Charging")):", value: "—")
        self.adapterRatingField = rating.1
        self.adapterPowerField = input.1
        self.adapterVoltageField = voltage.1
        self.chargingField = charging.1
        self.adapterRows = [rating.2, input.2, voltage.2, charging.2]
        
        return self.collapsibleSection("electrical", title: localizedString("Electrical details"), expandedByDefault: false, content: body)
    }
    
    private func initProcesses() -> NSView {
        if self.numberOfProcesses == 0 { return NSView() }
        
        let container: ProcessesView = ProcessesView(
            frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.processesHeight - Constants.Popup.separatorHeight),
            values: [(localizedString("Energy"), nil)],
            n: self.numberOfProcesses
        )
        container.heightAnchor.constraint(equalToConstant: container.frame.height).isActive = true
        self.processes = container
        
        let view = self.collapsibleSection("processes", title: localizedString("Top processes"), content: container)
        self.processesView = view
        return view
    }
    
    private func collapsibleSection(_ id: String, title: String, expandedByDefault: Bool = true, content: NSView) -> NSView {
        CollapsibleSection(key: "\(self.title)_section_\(id)", title: title, expandedByDefault: expandedByDefault, content: content)
    }

    // MARK: - Updates

    public func usageCallback(_ value: Battery_Usage) {
        let date = Date()
        self.apply(value, to: self.usageCache, render: self.renderUsage)
        DispatchQueue.main.async {
            self.chartHistory.append(value.level, charging: value.isCharging, connected: !value.isBatteryPowered, at: date)
            self.chart?.historyUpdated()
        }
    }

    private func renderUsage(_ value: Battery_Usage) {
        let flow = PowerFlow(value)

        self.dashboardBatteryView?.setValue(abs(value.level), connected: !value.isBatteryPowered, charging: value.isCharging)
        self.levelField?.stringValue = "\(Int(abs(value.level) * 100))%"
        self.levelField?.toolTip = "\(value.currentCapacity) mAh"
        self.statusField?.stringValue = self.statusText(value)
        if flow.batteryCharging > 0 {
            self.powerSummaryField?.stringValue = localizedString("Charging at %0", formatWatts(flow.batteryCharging))
        } else if flow.systemPower > 0 {
            self.powerSummaryField?.stringValue = localizedString("Mac using %0", formatWatts(flow.systemPower))
        } else {
            self.powerSummaryField?.stringValue = ""
        }

        self.powerFlowView?.setFlow(flow)

        self.barView?.setValue(ColorValue(Double(value.health)/100, color: .systemGreen))
        self.maxCapacityField?.stringValue = "\(value.maxCapacity) mAh"
        self.designedCapacityField?.stringValue = "\(value.designedCapacity) mAh"
        self.healthField?.stringValue = "\(value.health)%"
        self.cyclesField?.stringValue = "\(value.cycles)"
        if let value = value.temperature {
            self.temperatureField?.stringValue = temperature(value)
        } else {
            self.temperatureField?.stringValue = localizedString("Unavailable")
        }

        self.powerField?.stringValue = formatWatts(abs(value.batteryPower))
        self.currentField?.stringValue = "\(value.current) mA"
        self.voltageField?.stringValue = "\(value.voltage.roundTo(decimalPlaces: 2)) V"

        let plugged = !value.isBatteryPowered
        if self.adapterRows.first?.isHidden == plugged {
            self.adapterRows.forEach { $0.isHidden = !plugged }
            self.resizeToFitContent()
        }
        if plugged {
            self.adapterRatingField?.stringValue = value.ACwatts > 0 ? "\(value.ACwatts) W" : localizedString("Unknown")
            self.adapterPowerField?.stringValue = formatWatts(value.adapterPower)
            self.adapterVoltageField?.stringValue = "\(value.adapterVoltage.roundTo(decimalPlaces: 2)) V"
            self.chargingField?.stringValue = "\(value.chargingCurrent) mA · \((Double(value.chargingVoltage)/1000).roundTo(decimalPlaces: 2)) V"
        }
    }

    /// One line that says what the battery is doing and for how long.
    private func statusText(_ value: Battery_Usage) -> String {
        let short = self.timeFormat == "short"
        func duration(_ minutes: Int) -> String? {
            minutes > 0 ? Double(minutes*60).printSecondsToHoursMinutesSeconds(short: short) : nil
        }

        if value.isBatteryPowered {
            if let time = duration(value.timeToEmpty) {
                return localizedString("On battery · %0 left", time)
            }
            return value.timeToEmpty == -1 ? localizedString("On battery · estimating") : localizedString("On battery")
        }
        if value.isCharged && value.level >= 1 {
            return localizedString("Fully charged")
        }
        if value.isCharging {
            if let time = duration(value.timeToCharge) {
                return localizedString("Charging · %0 to full", time)
            }
            return localizedString("Charging")
        }
        if value.optimizedChargingEngaged {
            return localizedString("Plugged in · charging on hold")
        }
        return localizedString("Plugged in · not charging")
    }

    public func processCallback(_ list: [TopProcess]) {
        self.apply(list, to: self.processesCache, render: self.renderProcesses)
    }

    private func renderProcesses(_ list: [TopProcess]) {
        if list.count != self.processes?.count { self.processes?.clear() }

        for i in 0..<list.count {
            let process = list[i]
            // Energy impact as Activity Monitor shows it: a relative score, not a percentage.
            self.processes?.set(i, process, [String(format: "%.1f", process.usage)])
        }
    }

    public func numberOfProcessesUpdated() {
        if self.processes?.count == self.numberOfProcesses { return }

        DispatchQueue.main.async(execute: {
            guard self.contentLoaded else { return }
            self.processesView?.removeFromSuperview()
            self.processesView = nil
            self.processes = nil
            self.addSection(self.initProcesses())
            self.processesCache.initialized = false
            self.resizeToFitContent()
        })
    }

    // MARK: - Settings

    public override func settings() -> NSView? {
        let view = SettingsContainerView()

        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Power flow"), component: self.switchView(action: #selector(self.togglePowerFlow), state: self.powerFlowEnabled))
        ]))

        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Keyboard shortcut"), component: KeyboardShartcutView(
                callback: self.setKeyboardShortcut,
                value: self.keyboardShortcut
            ))
        ]))

        return view
    }

    @objc private func togglePowerFlow(_ sender: NSSwitch) {
        self.powerFlowEnabled = sender.state == .on
        guard self.contentLoaded else { return }
        // Rebuild now if the popup is on screen, otherwise on its next opening.
        let visible = self.window?.isVisible ?? false
        self.releaseContent()
        if visible {
            self.prepareForDisplay()
        }
    }
}

private func formatWatts(_ value: Double) -> String {
    let watts = max(value, 0)
    return watts < 10 ? String(format: "%.1f W", watts) : String(format: "%.0f W", watts)
}

/// Where the power comes from (charger, battery) and where it goes (chip, display, the rest, battery charging).
internal struct PowerFlow {
    struct Node {
        let name: String
        let watts: Double
        let color: NSColor
    }

    private static let minimum: Double = 0.05
    // Battery current below this, in mA, counts as neither charging nor discharging.
    private static let idleCurrent: Int = 20

    private(set) var sources: [Node] = []
    private(set) var sinks: [Node] = []
    private(set) var systemPower: Double = 0
    private(set) var batteryCharging: Double = 0

    init(_ value: Battery_Usage) {
        let plugged = !value.isBatteryPowered
        let battery = abs(value.batteryPower)
        let batteryIn = plugged && value.current > Self.idleCurrent ? battery : 0
        let batteryOut = value.isBatteryPowered || value.current < -Self.idleCurrent ? battery : 0
        var adapter = plugged ? max(value.adapterPower, 0) : 0

        var system = adapter + batteryOut - batteryIn
        if system < Self.minimum, let measured = value.systemPower, measured > 0 {
            system = measured
            if plugged && adapter < Self.minimum {
                adapter = max(system + batteryIn - batteryOut, 0)
            }
        }
        system = max(system, 0)

        let chip = min(max(value.chipPower ?? 0, 0), system)
        let display = min(max(value.displayPower ?? 0, 0), system - chip)
        let rest = system - chip - display

        self.systemPower = system
        self.batteryCharging = batteryIn
        self.sources = [
            Node(name: localizedString("Charger"), watts: adapter, color: .systemOrange),
            Node(name: localizedString("Battery"), watts: batteryOut, color: .systemGreen)
        ].filter { $0.watts >= Self.minimum }
        self.sinks = [
            Node(name: localizedString("Chip"), watts: chip, color: .systemBlue),
            Node(name: localizedString("Display"), watts: display, color: .systemYellow),
            Node(name: localizedString("Other"), watts: rest, color: .systemGray),
            Node(name: localizedString("Battery"), watts: batteryIn, color: .systemGreen)
        ].filter { $0.watts >= Self.minimum }
    }
}

/// A small Sankey diagram: sources on the left, consumers on the right, ribbons sized by watts.
internal class PowerFlowView: NSView {
    private var flow: PowerFlow? = nil

    private let barWidth: CGFloat = 6
    private let nodeGap: CGFloat = 4
    private let leftLabelWidth: CGFloat = 66
    private let rightLabelWidth: CGFloat = 112
    private let rightLineHeight: CGFloat = 14

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }

    public func setFlow(_ flow: PowerFlow) {
        self.flow = flow
        let parts = (flow.sources + flow.sinks).map { "\($0.name) \(formatWatts($0.watts))" }
        self.setAccessibilityLabel(parts.joined(separator: ", "))
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let area = self.bounds.insetBy(dx: Constants.Popup.margins, dy: 6)
        guard let flow = self.flow, !flow.sources.isEmpty, !flow.sinks.isEmpty else {
            self.drawEmpty(in: area)
            return
        }

        let leftX = area.minX + self.leftLabelWidth
        let rightX = area.maxX - self.rightLabelWidth - self.barWidth
        let left = self.layout(flow.sources, x: leftX, in: area)
        let right = self.layout(flow.sinks, x: rightX, in: area)
        let sourceTotal = flow.sources.reduce(0) { $0 + $1.watts }
        let sinkTotal = flow.sinks.reduce(0) { $0 + $1.watts }

        // Each source feeds every consumer in proportion to what that consumer draws.
        var rightCursor = right.map { $0.minY }
        for (i, source) in flow.sources.enumerated() {
            var leftCursor = left[i].minY
            for (j, sink) in flow.sinks.enumerated() {
                let leftThickness = left[i].height * CGFloat(sink.watts / sinkTotal)
                let rightThickness = right[j].height * CGFloat(source.watts / sourceTotal)
                self.ribbon(
                    from: NSRect(x: left[i].maxX, y: leftCursor, width: 0, height: leftThickness),
                    to: NSRect(x: right[j].minX, y: rightCursor[j], width: 0, height: rightThickness),
                    color: source.color
                )
                leftCursor += leftThickness
                rightCursor[j] += rightThickness
            }
        }

        for (node, rect) in zip(flow.sources, left) {
            node.color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
        }
        for (node, rect) in zip(flow.sinks, right) {
            node.color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
        }

        self.drawSourceLabels(flow.sources, rects: left, rightEdge: leftX - 6)
        self.drawSinkLabels(flow.sinks, rects: right, leftEdge: rightX + self.barWidth + 6, area: area)
    }

    private func layout(_ nodes: [PowerFlow.Node], x: CGFloat, in area: NSRect) -> [NSRect] {
        let total = nodes.reduce(0) { $0 + $1.watts }
        let available = area.height - self.nodeGap * CGFloat(nodes.count - 1)
        var y = area.minY
        return nodes.map { node in
            let height = max(available * CGFloat(node.watts / total), 2)
            defer { y += height + self.nodeGap }
            return NSRect(x: x, y: y, width: self.barWidth, height: height)
        }
    }

    private func ribbon(from start: NSRect, to end: NSRect, color: NSColor) {
        guard start.height > 0.1 || end.height > 0.1 else { return }
        let midX = (start.minX + end.minX) / 2
        let path = NSBezierPath()
        path.move(to: NSPoint(x: start.minX, y: start.minY))
        path.curve(to: NSPoint(x: end.minX, y: end.minY), controlPoint1: NSPoint(x: midX, y: start.minY), controlPoint2: NSPoint(x: midX, y: end.minY))
        path.line(to: NSPoint(x: end.minX, y: end.maxY))
        path.curve(to: NSPoint(x: start.minX, y: start.maxY), controlPoint1: NSPoint(x: midX, y: end.maxY), controlPoint2: NSPoint(x: midX, y: start.maxY))
        path.close()
        color.withAlphaComponent(0.3).setFill()
        path.fill()
    }

    private func drawSourceLabels(_ nodes: [PowerFlow.Node], rects: [NSRect], rightEdge: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        let nameAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        let valueAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        let width = self.leftLabelWidth - 6

        for (node, rect) in zip(nodes, rects) {
            let top = max(rect.midY - 14, self.bounds.minY)
            NSString(string: node.name).draw(in: NSRect(x: rightEdge - width, y: top, width: width, height: 13), withAttributes: nameAttributes)
            NSString(string: formatWatts(node.watts)).draw(in: NSRect(x: rightEdge - width, y: top + 12, width: width, height: 16), withAttributes: valueAttributes)
        }
    }

    private func drawSinkLabels(_ nodes: [PowerFlow.Node], rects: [NSRect], leftEdge: CGFloat, area: NSRect) {
        // Labels sit beside their bar, pushed apart when small bars crowd together.
        var centers = rects.map { $0.midY }
        for i in centers.indices.dropFirst() {
            centers[i] = max(centers[i], centers[i-1] + self.rightLineHeight)
        }
        if let last = centers.last, last + self.rightLineHeight/2 > self.bounds.maxY {
            centers[centers.count-1] = self.bounds.maxY - self.rightLineHeight/2
            for i in centers.indices.dropLast().reversed() {
                centers[i] = min(centers[i], centers[i+1] - self.rightLineHeight)
            }
        }

        let nameStyle = NSMutableParagraphStyle()
        nameStyle.lineBreakMode = .byTruncatingTail
        let nameAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: nameStyle]
        let valueStyle = NSMutableParagraphStyle()
        valueStyle.alignment = .right
        let valueAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor, .paragraphStyle: valueStyle]
        let width = area.maxX - leftEdge

        for (node, center) in zip(nodes, centers) {
            let top = center - self.rightLineHeight/2
            NSString(string: node.name).draw(in: NSRect(x: leftEdge, y: top + 1, width: width - 40, height: self.rightLineHeight), withAttributes: nameAttributes)
            NSString(string: formatWatts(node.watts)).draw(in: NSRect(x: leftEdge, y: top, width: width, height: self.rightLineHeight), withAttributes: valueAttributes)
        }
    }

    private func drawEmpty(in area: NSRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let text = NSString(string: localizedString("Power readings are not available on this Mac"))
        text.draw(in: NSRect(x: area.minX, y: area.midY - 8, width: area.width, height: 16), withAttributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.tertiaryLabelColor,
            .paragraphStyle: style
        ])
    }
}

internal class BatteryView: NSView {
    private var percentage: Double = 0
    private var connected: Bool = false
    private var charging: Bool = false
    
    public override init(frame: NSRect = NSRect.zero) {
        super.init(frame: frame)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        
        let scale: CGFloat = Swift.min(self.frame.width/130, self.frame.height/60, 1)
        let w: CGFloat = 130 * scale
        let h: CGFloat = 60 * scale
        let x: CGFloat = (self.frame.width - w)/2
        let y: CGFloat = (self.frame.size.height - h) / 2
        let lineWidth: CGFloat = Swift.max(1, 2*scale)
        let pointWidth: CGFloat = 7 * scale
        let batteryFrame = NSBezierPath(roundedRect: NSRect(
            x: x + lineWidth/2,
            y: y + lineWidth/2,
            width: w - pointWidth - lineWidth,
            height: h - lineWidth
        ), xRadius: 16*scale, yRadius: 16*scale)
        
        NSColor.secondaryLabelColor.set()
        
        let bPX: CGFloat = batteryFrame.bounds.origin.x + batteryFrame.bounds.width
        let bPY: CGFloat = batteryFrame.bounds.origin.y + (batteryFrame.bounds.height/2) - (12*scale)
        let batteryPoint = NSBezierPath(roundedRect: NSRect(x: bPX, y: bPY, width: pointWidth, height: 24*scale), xRadius: 6*scale, yRadius: 6*scale)
        batteryPoint.fill()
        
        let batteryPointSeparator = NSBezierPath()
        batteryPointSeparator.move(to: CGPoint(x: bPX, y: batteryFrame.bounds.origin.y))
        batteryPointSeparator.line(to: CGPoint(x: bPX, y: batteryFrame.bounds.origin.y + batteryFrame.bounds.height))
        ctx.saveGState()
        ctx.setBlendMode(.destinationOut)
        NSColor.textColor.set()
        batteryPointSeparator.lineWidth = 6*scale
        batteryPointSeparator.stroke()
        ctx.restoreGState()
        
        batteryFrame.lineWidth = lineWidth
        batteryFrame.stroke()
        
        if self.percentage == 0 {
            return
        }
        
        let innerPadding: CGFloat = 5 * scale
        let innerHeight: CGFloat = h - (innerPadding*2)
        let minWidth: CGFloat = 8 * scale
        let track: CGFloat = w - (16*scale)
        var fillWidth: CGFloat = 0
        if self.percentage > 0 {
            fillWidth = minWidth + (track - minWidth) * CGFloat(self.percentage)
        }
        let fillRadius: CGFloat = Swift.min(12*scale, fillWidth/2, innerHeight/2)
        let inner = NSBezierPath(roundedRect: NSRect(
            x: x + innerPadding,
            y: y + innerPadding,
            width: fillWidth,
            height: innerHeight
        ), xRadius: fillRadius, yRadius: fillRadius)
        self.percentage.batteryColorV2().set()
        inner.lineWidth = 0
        inner.stroke()
        inner.close()
        inner.fill()
        
        if self.connected {
            let center = CGPoint(
                x: batteryFrame.bounds.origin.x + (batteryFrame.bounds.width/2),
                y: batteryFrame.bounds.origin.y + (batteryFrame.bounds.height/2)
            )
            let symbolName: String = self.charging ? "bolt.fill" : "powerplug.fill"
            let symbolSize: CGFloat = 24 * scale
            
            if self.percentage > 0.55 {
                guard let body = self.coloredSymbol(symbolName, color: .white, size: symbolSize) else { return }
                let size: NSSize = body.size
                body.draw(in: NSRect(x: center.x - (size.width/2), y: center.y - (size.height/2), width: size.width, height: size.height))
                return
            }
            
            guard let outline = self.coloredSymbol(symbolName, color: .black, size: symbolSize),
                  let body = self.coloredSymbol(symbolName, color: self.percentage.batteryColorV2(), size: symbolSize) else { return }
            
            let size: NSSize = body.size
            let border: CGFloat = Swift.max(1, 2*scale)
            let origin = CGPoint(x: center.x - (size.width/2), y: center.y - (size.height/2))
            
            let steps: Int = 24
            for i in 0..<steps {
                let angle: CGFloat = (CGFloat(i) / CGFloat(steps)) * 2 * .pi
                outline.draw(in: NSRect(
                    x: origin.x + (cos(angle) * border),
                    y: origin.y + (sin(angle) * border),
                    width: size.width,
                    height: size.height
                ), from: .zero, operation: .destinationOut, fraction: 1.0)
            }
            body.draw(in: NSRect(origin: origin, size: size))
        }
    }
    
    public func setValue(_ value: Double, connected: Bool, charging: Bool) {
        if self.percentage == value && self.connected == connected && self.charging == charging { return }
        
        self.percentage = value
        self.connected = connected
        self.charging = charging
        
        DispatchQueue.main.async(execute: {
            self.display()
        })
    }
    
    private func coloredSymbol(_ name: String, color: NSColor, size: CGFloat) -> NSImage? {
        var config = NSImage.SymbolConfiguration(pointSize: size, weight: .bold)
        config = config.applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        image?.isTemplate = false
        return image
    }
}
