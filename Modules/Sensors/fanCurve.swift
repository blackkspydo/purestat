//
//  fanCurve.swift
//  Sensors
//
//  App side of fan control. The curve itself runs in the privileged helper;
//  this stores the settings, starts and stops the helper's work, starts it
//  again after sleep, and provides the views shown in the combined popup.
//

import Cocoa
import Kit

internal enum FanCurveSource: String {
    case cpu
    case cpuAndGPU
}

internal let FanCurveSources: [KeyValue_t] = [
    KeyValue_t(key: FanCurveSource.cpu.rawValue, value: "Hottest CPU sensor"),
    KeyValue_t(key: FanCurveSource.cpuAndGPU.rawValue, value: "Hottest CPU or GPU sensor")
]

internal enum FanControlMode: String, CaseIterable {
    /// macOS controls the fans.
    case auto
    /// Both fans at a speed the user picks.
    case manual
    /// The helper follows the temperature curve.
    case curve
    /// Both fans at full speed until switched back.
    case max

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .manual: return "Manual"
        case .curve: return "Curve"
        case .max: return "Max"
        }
    }
}

internal let FanControlModes: [KeyValue_t] = FanControlMode.allCases.map { KeyValue_t(key: $0.rawValue, value: $0.title) }

internal final class FanCurveManager {
    static let shared = FanCurveManager()

    enum Phase: Equatable {
        case off
        case starting
        /// The helper is running the curve.
        case armed
        /// The helper holds the fans at full speed.
        case max
        /// The helper holds the fans at the speed the user picked.
        case manual
        /// Handed back for a reason that passes (sleep); it starts again by itself.
        case paused
        /// macOS is waiting for the user to allow the helper in Login Items.
        case approval
        /// Handed back for good, with the reason. Only the user turns it back on.
        case stopped(String)
    }

    /// What the status line should look like.
    enum Indicator {
        case off, watching, controlling, manual, max, busy, stopped
    }

    private(set) var phase: Phase = .off
    /// Supplies the module's sensor list.
    var sensors: () -> [Sensor_p] = { [] }

    private var observers: [() -> Void] = []
    /// The closure runs on the main queue whenever the phase or the reported temperature changes.
    func observe(_ observer: @escaping () -> Void) {
        self.observers.append(observer)
    }
    private func onChange() {
        self.observers.forEach { $0() }
    }

    private let enabledKey = "Sensors_fanCurveEnabled"
    private let configKey = "Sensors_fanCurve"
    private let sourceKey = "Sensors_fanCurveSource"

    /// Invalidates retries and replies that belong to an earlier start or stop.
    private var generation: Int = 0
    private let retryDelay: TimeInterval = 5
    private let maxAttempts: Int = 12
    /// Hand-backs in a row that were answered by starting again.
    private var restarts: Int = 0

    /// Full speed is never remembered across launches: the app starts in Auto or Curve.
    private var maxActive: Bool = false
    /// A fixed speed is not remembered either, only the speed last picked.
    private var manualActive: Bool = false
    private let manualKey = "Sensors_fanManualPercent"
    private(set) lazy var manualPercent: Int = min(max(Store.shared.int(key: self.manualKey, defaultValue: 50), 0), 100)
    private var curveEnabled: Bool {
        get { Store.shared.bool(key: self.enabledKey, defaultValue: false) }
        set { Store.shared.set(key: self.enabledKey, value: newValue) }
    }

    var mode: FanControlMode {
        if self.maxActive { return .max }
        if self.manualActive { return .manual }
        return self.curveEnabled ? .curve : .auto
    }

    var config: FanCurveConfig {
        let raw = Store.shared.string(key: self.configKey, defaultValue: "")
        guard let data = raw.data(using: .utf8),
              let config = try? JSONDecoder().decode(FanCurveConfig.self, from: data), config.isValid else {
            return .standard
        }
        return config
    }

    var source: FanCurveSource {
        FanCurveSource(rawValue: Store.shared.string(key: self.sourceKey, defaultValue: FanCurveSource.cpu.rawValue)) ?? .cpu
    }

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(self.statusChanged), name: .fanControlStatus, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.controlLost), name: .fanControlLost, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.didWake), name: NSWorkspace.didWakeNotification, object: nil)
        // Development aid, to be removed with the capture hook: object is "mode" or "mode|percent".
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.blackkspydo.purestat.debug.fanmode"), object: nil, queue: .main) { [weak self] notification in
            guard let self, let parts = (notification.object as? String)?.split(separator: "|"), let first = parts.first else { return }
            if first == "uninstall-helper" {
                self.setMode(.auto)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { SMCHelper.shared.uninstall(silent: true) }
                return
            }
            guard let mode = FanControlMode(rawValue: String(first)) else { return }
            if parts.count > 1, let percent = Int(parts[1]) { self.setManualPercent(percent) }
            if mode != self.mode { self.setMode(mode) }
        }
    }

    // MARK: - commands

    /// Called once at launch, after the sensor list exists.
    func start() {
        guard self.curveEnabled else { return }
        guard SMCHelper.shared.isInstalled else {
            self.stop("the fan helper is not installed")
            return
        }
        self.apply(after: 2)
    }

    func setMode(_ mode: FanControlMode) {
        self.generation += 1
        self.restarts = 0
        switch mode {
        case .auto:
            self.maxActive = false
            self.manualActive = false
            self.curveEnabled = false
            self.set(.off)
            SMCHelper.shared.disarm()
        case .curve:
            self.maxActive = false
            self.manualActive = false
            self.curveEnabled = true
            self.withHelper { self.apply(after: $0) }
        case .manual:
            self.maxActive = false
            self.manualActive = true
            self.withHelper { self.apply(after: $0) }
        case .max:
            self.manualActive = false
            self.maxActive = true
            self.withHelper { self.apply(after: $0) }
        }
    }

    /// The speed for Manual, as a share of each fan's range. Takes effect at once while Manual is on.
    func setManualPercent(_ percent: Int) {
        let percent = min(max(percent, 0), 100)
        guard percent != self.manualPercent else { return }
        self.manualPercent = percent
        Store.shared.set(key: self.manualKey, value: percent)
        if self.phase == .manual {
            self.writeFixed(percent: Double(percent))
        }
        self.onChange()
    }

    /// Returns false, and changes nothing, when the curve is not a valid one.
    @discardableResult
    func setConfig(_ config: FanCurveConfig) -> Bool {
        guard config.isValid, let data = try? JSONEncoder().encode(config), let raw = String(data: data, encoding: .utf8) else {
            return false
        }
        guard config != self.config else { return true }
        Store.shared.set(key: self.configKey, value: raw)
        self.restartCurveIfRunning()
        return true
    }

    func setSource(_ source: FanCurveSource) {
        guard source != self.source else { return }
        Store.shared.set(key: self.sourceKey, value: source.rawValue)
        self.restartCurveIfRunning()
    }

    /// Hands the fans back when the app quits. The helper does the same when the app disappears.
    func terminate() {
        guard self.phase != .off else { return }
        self.generation += 1
        SMCHelper.shared.disarm()
    }

    // MARK: - status text

    var indicator: Indicator {
        switch self.phase {
        case .off: return .off
        case .starting, .paused, .approval: return .busy
        case .stopped: return .stopped
        case .max: return .max
        case .manual: return .manual
        case .armed: return self.curveStatus?.curveControlling == true ? .controlling : .watching
        }
    }

    var statusTitle: String {
        switch self.phase {
        case .off: return "macOS controls the fans"
        case .starting: return "Starting…"
        case .paused: return "Paused"
        case .approval: return "Waiting for approval"
        case .stopped: return "Stopped"
        case .max: return "Full speed"
        case .manual: return "Manual speed"
        case .armed: return self.indicator == .controlling ? "Curve is driving the fans" : "Curve is watching"
        }
    }

    var statusDetail: String {
        switch self.phase {
        case .off: return "The curve is off."
        case .starting: return "Talking to the fan helper."
        case .paused: return "Starting again in a few seconds."
        case .approval: return "Allow Stats in System Settings › Login Items."
        case .stopped(let reason): return reason.prefix(1).uppercased() + reason.dropFirst() + "."
        case .max: return "Fans stay at 100% until you switch back."
        case .manual: return "Fans stay at \(self.manualPercent)% until you switch back."
        case .armed:
            let now = self.curveStatus?.temperature.map { temperature($0) }
            if self.indicator == .controlling {
                return now.map { "Hottest sensor \($0)." } ?? "Following the curve."
            }
            let takeover = temperature(self.config.points.first?.temperature ?? 0)
            return "macOS has the fans until \(takeover)" + (now.map { ", now \($0)." } ?? ".")
        }
    }

    var statusShort: String {
        switch self.phase {
        case .off: return "Automatic"
        case .starting: return "Starting…"
        case .paused: return "Paused"
        case .approval: return "Needs approval"
        case .stopped: return "Stopped"
        case .max: return "Max"
        case .manual: return "Manual · \(self.manualPercent)%"
        case .armed: return self.indicator == .controlling ? "Curve · driving" : "Curve · watching"
        }
    }

    /// One line for places that have room for nothing more.
    var statusText: String {
        if case .stopped = self.phase { return "Stopped: \(self.statusDetail)" }
        return "\(self.statusTitle). \(self.statusDetail)"
    }

    /// The temperature the helper last used, while the curve runs.
    var temperatureInUse: Double? { self.curveStatus?.temperature }

    private var curveStatus: FanControlStatus? {
        guard self.phase == .armed, let status = SMCHelper.shared.fanStatus, status.state == .curve else { return nil }
        return status
    }

    // MARK: - internals

    private func set(_ phase: Phase) {
        self.phase = phase
        self.onChange()
    }

    private func stop(_ reason: String) {
        self.generation += 1
        self.maxActive = false
        self.manualActive = false
        self.curveEnabled = false
        self.set(.stopped(reason))
    }

    private func restartCurveIfRunning() {
        guard self.mode == .curve, self.phase == .armed || self.phase == .starting || self.phase == .paused else { return }
        // Several quick edits become one restart.
        self.apply(after: 1)
    }

    /// Runs `then` with the delay to use, installing the helper first when it is missing.
    private func withHelper(_ then: @escaping (TimeInterval) -> Void) {
        if SMCHelper.shared.isInstalled {
            then(0)
            return
        }
        let generation = self.generation
        self.set(.starting)
        SMCHelper.shared.install { [weak self] state in
            DispatchQueue.main.async {
                guard let self, generation == self.generation, self.mode != .auto else { return }
                switch state {
                case .enabled:
                    NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": true])
                    then(1)
                case .requiresApproval:
                    self.waitForApproval()
                case .failed:
                    self.stop("the fan helper could not be installed")
                }
            }
        }
    }

    /// Opens Login Items and carries on as soon as the helper has been allowed there.
    private func waitForApproval() {
        self.generation += 1
        let generation = self.generation
        self.set(.approval)
        SMCHelper.shared.openLoginItems()
        self.pollApproval(generation, remaining: 150)
    }

    private func pollApproval(_ generation: Int, remaining: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, generation == self.generation, self.mode != .auto else { return }
            if SMCHelper.shared.isInstalled {
                NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": true])
                self.apply(after: 1)
            } else if remaining > 0 {
                self.pollApproval(generation, remaining: remaining - 1)
            } else {
                self.stop("the fan helper was not allowed in Login Items")
            }
        }
    }

    private func selection() -> (sensors: [String], guards: [String]) {
        let usable = self.sensors().filter {
            $0.type == .temperature && !$0.isComputed && $0.key.count == 4 && $0.key.hasPrefix("T")
        }
        let cpu = usable.filter { $0.group == .CPU }.map { $0.key }
        let gpu = usable.filter { $0.group == .GPU }.map { $0.key }
        switch self.source {
        case .cpu: return (cpu, gpu)
        case .cpuAndGPU: return (cpu + gpu, [])
        }
    }

    /// Starts whatever the current mode asks for.
    private func apply(after delay: TimeInterval, attempt: Int = 1) {
        self.generation += 1
        let generation = self.generation
        if attempt == 1 && self.phase != .paused {
            self.set(.starting)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.generation else { return }
            switch self.mode {
            case .auto: return
            case .max: self.applyFixed(percent: 100, phase: .max)
            case .manual: self.applyFixed(percent: Double(self.manualPercent), phase: .manual)
            case .curve: self.applyCurve(generation, attempt: attempt)
            }
        }
    }

    private var realFans: [Fan] {
        self.sensors().compactMap { $0 as? Fan }.filter { !$0.isComputed && $0.maxSpeed > 0 }
    }

    private func applyFixed(percent: Double, phase: Phase) {
        guard !self.realFans.isEmpty else {
            self.stop("no fans were found")
            return
        }
        self.realFans.forEach { SMCHelper.shared.setFanMode($0.id, mode: FanMode.forced.rawValue) }
        self.writeFixed(percent: percent)
        // The helper's next status report confirms it, or says why not.
        self.set(phase)
    }

    /// Every fan at the same share of its own range, so two different fans move together.
    private func writeFixed(percent: Double) {
        self.realFans.forEach { fan in
            let low = Swift.min(fan.minSpeed, fan.maxSpeed)
            SMCHelper.shared.setFanSpeed(fan.id, speed: Int((low + (fan.maxSpeed - low) * percent / 100).rounded()))
        }
    }

    private func applyCurve(_ generation: Int, attempt: Int) {
        let selection = self.selection()
        guard !selection.sensors.isEmpty else {
            self.stop("no CPU temperature sensor was found")
            return
        }
        SMCHelper.shared.armCurve(self.config, sensors: selection.sensors, guardSensors: selection.guards) { [weak self] reason in
            guard let self, generation == self.generation, self.mode == .curve else { return }
            guard let reason else {
                self.set(.armed)
                return
            }
            let passing = reason == FanController.Rejection.sleeping.rawValue || reason == FanController.Rejection.releasePending.rawValue
            if passing && attempt < self.maxAttempts {
                self.set(.paused)
                self.apply(after: self.retryDelay, attempt: attempt + 1)
            } else {
                self.stop(reason)
            }
        }
    }

    /// A hand-back that is no fault: start again, but not for ever.
    private func restart() {
        self.restarts += 1
        guard self.restarts <= self.maxAttempts else {
            self.stop("the fans could not be taken over")
            return
        }
        self.set(.paused)
        self.apply(after: self.retryDelay)
    }

    @objc private func statusChanged() {
        guard self.phase == .armed || self.phase == .max || self.phase == .manual, let status = SMCHelper.shared.fanStatus else { return }
        switch status.state {
        case .curve:
            guard self.phase == .armed else { return }
            self.restarts = 0
            self.onChange()
        case .manual:
            if self.phase == .armed {
                self.stop("manual fan control was used")
            } else {
                self.restarts = 0
                self.onChange()
            }
        case .idle:
            // Sleep, a stalled app, or the fans being set to automatic by hand: nothing is wrong,
            // so it starts again. Anything else is a fault and stays off.
            if let fault = status.fault, fault != FanController.sleepReason, fault != FanController.leaseReason {
                self.stop(fault)
            } else {
                self.restart()
            }
        }
    }

    /// The helper went away without a status (it restarted). Its successor starts idle.
    @objc private func controlLost() {
        guard self.phase == .armed || self.phase == .max || self.phase == .manual else { return }
        self.restart()
    }

    @objc private func didWake() {
        guard self.mode != .auto, self.phase == .armed || self.phase == .max || self.phase == .manual || self.phase == .paused else { return }
        self.set(.paused)
        self.apply(after: self.retryDelay)
    }
}

// MARK: - views for the combined popup

/// A rounded box that groups one topic.
internal class FanCard: NSStackView {
    init(title: String, settings: Bool = false) {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .width
        self.spacing = 8
        self.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        self.wantsLayer = true
        self.layer?.cornerRadius = BentoBox.radius
        self.layer?.cornerCurve = .continuous

        let label = LabelField(title)
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        var header: [NSView] = [label, NSView()]
        if settings {
            let gear = NSButton()
            gear.bezelStyle = .regularSquare
            gear.imageScaling = .scaleProportionallyDown
            gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
            gear.contentTintColor = .tertiaryLabelColor
            gear.isBordered = false
            gear.focusRingType = .none
            gear.toolTip = "Open fan settings"
            gear.target = self
            gear.action = #selector(self.openSettings)
            gear.widthAnchor.constraint(equalToConstant: 16).isActive = true
            header.append(gear)
        }
        let row = NSStackView(views: header)
        row.orientation = .horizontal
        row.heightAnchor.constraint(equalToConstant: 14).isActive = true
        self.addArrangedSubview(row)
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

    @objc private func openSettings() {
        self.window?.setIsVisible(false)
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": "Sensors"])
    }
}

/// A thin horizontal bar filled to a share of its width.
internal final class FanBar: NSView {
    var fraction: Double = 0 { didSet { self.needsDisplay = true } }
    var color: NSColor = .controlAccentColor { didSet { self.needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 4) }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: (self.bounds.height - 4) / 2, width: self.bounds.width, height: 4)
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let share = Swift.min(Swift.max(self.fraction, 0), 1)
        guard share > 0 else { return }
        var fill = track
        fill.size.width = Swift.max(4, track.width * share)
        self.color.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
    }
}

/// The curve with a marker at the temperature the helper is using.
internal final class FanCurveGraph: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 84) }

    override func draw(_ dirtyRect: NSRect) {
        let manager = FanCurveManager.shared
        let points = manager.config.points
        guard let first = points.first, let last = points.last else { return }
        let plot = self.bounds.insetBy(dx: 2, dy: 6)
        let low: Double = 40, high: Double = 108
        let x: (Double) -> CGFloat = { plot.minX + CGFloat(($0 - low) / (high - low)) * plot.width }
        let y: (Double) -> CGFloat = { plot.minY + CGFloat($0 / 100) * plot.height }

        let line = NSBezierPath()
        line.move(to: NSPoint(x: x(low), y: y(first.percent)))
        points.forEach { line.line(to: NSPoint(x: x($0.temperature), y: y($0.percent))) }
        line.line(to: NSPoint(x: x(high), y: y(last.percent)))

        let area = line.copy() as? NSBezierPath ?? NSBezierPath()
        area.line(to: NSPoint(x: x(high), y: plot.minY))
        area.line(to: NSPoint(x: x(low), y: plot.minY))
        area.close()
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        area.fill()

        NSColor.controlAccentColor.setStroke()
        line.lineWidth = 2
        line.lineJoinStyle = .round
        line.stroke()

        if let now = manager.temperatureInUse {
            let marker = NSBezierPath()
            let position = x(Swift.min(Swift.max(now, low), high))
            marker.move(to: NSPoint(x: position, y: plot.minY))
            marker.line(to: NSPoint(x: position, y: plot.maxY))
            marker.setLineDash([3, 4], count: 2, phase: 0)
            NSColor.labelColor.withAlphaComponent(0.7).setStroke()
            marker.stroke()
        }
    }
}

/// Mode switch, status and both fans.
internal final class FanControlView: FanCard, CombinedSection_p {
    let sectionTitle: String = "Fans"
    var sectionChanged: (() -> Void)?
    private(set) var sectionValue: String = "0 RPM"
    var sectionDetail: String { FanCurveManager.shared.statusShort }
    var showsDetail: Bool = false {
        didSet { self.graphBox.isHidden = !self.showsDetail }
    }

    private let modes = NSSegmentedControl(labels: FanControlMode.allCases.map { $0.title }, trackingMode: .selectOne, target: nil, action: nil)
    private let dot = NSImageView()
    private let titleField = LabelField("")
    private let detailField = LabelField("")
    private let rows = NSStackView()
    private let slider = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let sliderValue = LabelField("")
    private let sliderRow = NSStackView()
    private let graphBox = NSStackView()
    private let graph = FanCurveGraph()
    private let graphCaption = LabelField("")
    private var fans: [String: (bar: FanBar, value: NSTextField, range: ClosedRange<Double>)] = [:]

    init() {
        super.init(title: "Fans", settings: true)

        self.modes.segmentDistribution = .fillEqually
        self.modes.target = self
        self.modes.action = #selector(self.fanModeSelected)
        self.modes.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.addArrangedSubview(self.modes)
        self.modes.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -24).isActive = true

        self.dot.imageScaling = .scaleNone
        self.dot.widthAnchor.constraint(equalToConstant: 18).isActive = true
        self.dot.heightAnchor.constraint(equalToConstant: 16).isActive = true
        self.titleField.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        self.titleField.textColor = .labelColor
        self.detailField.font = NSFont.systemFont(ofSize: 11)
        self.detailField.textColor = .secondaryLabelColor
        self.detailField.maximumNumberOfLines = 2
        self.detailField.lineBreakMode = .byWordWrapping
        self.detailField.cell?.wraps = true
        self.detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.detailField.preferredMaxLayoutWidth = Constants.Popup.width - 24 - 18

        let text = NSStackView(views: [self.titleField, self.detailField])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let status = NSStackView(views: [self.dot, text])
        status.orientation = .horizontal
        status.alignment = .top
        status.spacing = 8
        status.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 0, right: 0)
        self.dot.setContentHuggingPriority(.required, for: .horizontal)

        self.rows.orientation = .vertical
        self.rows.alignment = .width
        self.rows.spacing = 4
        self.addArrangedSubview(self.rows)

        let sliderName = LabelField("Speed", size: 13)
        sliderName.textColor = .secondaryLabelColor
        sliderName.widthAnchor.constraint(equalToConstant: 40).isActive = true
        self.slider.target = self
        self.slider.action = #selector(self.speedPicked)
        self.slider.isContinuous = true
        self.slider.controlSize = .small
        self.slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.sliderValue.alignment = .right
        self.sliderValue.textColor = .labelColor
        self.sliderValue.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        self.sliderValue.widthAnchor.constraint(equalToConstant: 74).isActive = true
        self.sliderRow.orientation = .horizontal
        self.sliderRow.alignment = .centerY
        self.sliderRow.spacing = 8
        self.sliderRow.addArrangedSubview(sliderName)
        self.sliderRow.addArrangedSubview(self.slider)
        self.sliderRow.addArrangedSubview(self.sliderValue)
        self.sliderRow.heightAnchor.constraint(equalToConstant: 22).isActive = true
        self.sliderRow.isHidden = true
        self.addArrangedSubview(self.sliderRow)
        self.sliderRow.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -24).isActive = true

        self.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -24).isActive = true
        text.setHuggingPriority(.defaultLow, for: .horizontal)

        self.graphCaption.font = NSFont.systemFont(ofSize: 10)
        self.graphCaption.textColor = .tertiaryLabelColor
        self.graphBox.orientation = .vertical
        self.graphBox.alignment = .width
        self.graphBox.spacing = 2
        self.graphBox.addArrangedSubview(self.graph)
        let caption = NSStackView(views: [self.graphCaption, NSView()])
        caption.orientation = .horizontal
        self.graphBox.addArrangedSubview(caption)
        self.graphBox.isHidden = true
        self.addArrangedSubview(self.graphBox)
        self.graphBox.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -24).isActive = true
        self.setCustomSpacing(12, after: status)

        FanCurveManager.shared.observe { [weak self] in
            self?.refresh()
        }
        self.refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setup(_ sensors: [Sensor_p]?) {
        guard let sensors else { return }
        self.rows.subviews.forEach { $0.removeFromSuperview() }
        self.fans = [:]
        sensors.compactMap { $0 as? Fan }.filter { !$0.isComputed }.forEach { fan in
            let name = LabelField(fan.name, size: 13)
            name.textColor = .secondaryLabelColor
            name.widthAnchor.constraint(equalToConstant: 40).isActive = true
            let bar = FanBar()
            bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let value = LabelField("")
            value.alignment = .right
            value.textColor = .labelColor
            value.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            value.widthAnchor.constraint(equalToConstant: 74).isActive = true
            let row = NSStackView(views: [name, bar, value])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.heightAnchor.constraint(equalToConstant: 18).isActive = true
            self.rows.addArrangedSubview(row)
            self.fans[fan.key] = (bar, value, fan.minSpeed...Swift.max(fan.maxSpeed, fan.minSpeed + 1))
        }
        self.update(sensors, force: true)
        self.refresh()
    }

    func usageCallback(_ sensors: [Sensor_p]) {
        DispatchQueue.main.async {
            self.update(sensors, force: false)
        }
    }

    private func update(_ sensors: [Sensor_p], force: Bool) {
        var fastest: Double = 0
        let visible = force || (self.window?.isVisible ?? false)
        sensors.forEach { sensor in
            guard let fan = sensor as? Fan, let row = self.fans[fan.key] else { return }
            fastest = Swift.max(fastest, fan.value)
            guard visible else { return }
            row.value.stringValue = fan.formattedValue
            row.bar.fraction = fan.value <= 0 ? 0 : (fan.value - row.range.lowerBound) / (row.range.upperBound - row.range.lowerBound)
            row.bar.fraction = fan.value > 0 ? Swift.max(row.bar.fraction, 0.04) : 0
        }
        let value = fastest >= 1000 ? String(format: "%.1fk RPM", fastest / 1000) : "\(Int(fastest)) RPM"
        if value != self.sectionValue {
            self.sectionValue = value
            self.sectionChanged?()
            NotificationCenter.default.post(name: .combinedReadings, object: nil)
        }
    }

    private func refresh() {
        let manager = FanCurveManager.shared
        self.modes.selectedSegment = FanControlMode.allCases.firstIndex(of: manager.mode) ?? 0
        self.titleField.stringValue = manager.statusTitle
        self.detailField.stringValue = manager.statusDetail
        self.detailField.toolTip = manager.statusDetail

        // A symbol as well as a colour, so the state does not depend on colour alone.
        let symbol: String
        let color: NSColor
        switch manager.indicator {
        case .off: (symbol, color) = ("fan", .secondaryLabelColor)
        case .watching: (symbol, color) = ("eye.fill", .systemGreen)
        case .controlling: (symbol, color) = ("fan.fill", .controlAccentColor)
        case .max: (symbol, color) = ("wind", .systemOrange)
        case .manual: (symbol, color) = ("slider.horizontal.3", .controlAccentColor)
        case .busy: (symbol, color) = ("hourglass", .secondaryLabelColor)
        case .stopped: (symbol, color) = ("exclamationmark.triangle.fill", .systemYellow)
        }
        self.dot.image = NSImage(systemSymbolName: symbol, accessibilityDescription: manager.statusShort)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        self.dot.contentTintColor = color
        let barColor: NSColor = manager.indicator == .max ? .systemOrange : (manager.indicator == .controlling || manager.indicator == .manual) ? .controlAccentColor : .secondaryLabelColor
        let showSlider = manager.mode == .manual
        if self.sliderRow.isHidden == showSlider { self.sliderRow.isHidden = !showSlider }
        if !self.dragging { self.slider.integerValue = manager.manualPercent }
        self.sliderValue.stringValue = "\(manager.manualPercent)%"
        self.fans.values.forEach { $0.bar.color = barColor }
        self.graph.needsDisplay = true
        let points = manager.config.points
        if let first = points.first, let last = points.last {
            self.graphCaption.stringValue = "Curve: from \(Int(first.percent))% at \(temperature(first.temperature)) to \(Int(last.percent))% at \(temperature(last.temperature))"
        }
        self.sectionChanged?()
    }

    private var dragging: Bool = false

    @objc private func speedPicked() {
        // Whole steps of five keep the helper from being written to on every pixel of a drag.
        let percent = Int((self.slider.doubleValue / 5).rounded()) * 5
        self.dragging = NSApp.currentEvent?.type == .leftMouseDragged || NSApp.currentEvent?.type == .leftMouseDown
        FanCurveManager.shared.setManualPercent(percent)
    }

    @objc private func fanModeSelected() {
        let index = self.modes.selectedSegment
        guard FanControlMode.allCases.indices.contains(index) else { return }
        FanCurveManager.shared.setMode(FanControlMode.allCases[index])
    }
}

/// The few temperatures worth a glance: hottest CPU and GPU, storage and battery,
/// one small tile each. Clicking any of them opens the full sensor list.
internal final class TemperatureSummaryView: NSStackView, CombinedSection_p, CombinedTemperatures_p {
    let sectionTitle: String = "Temperature"
    var sectionChanged: (() -> Void)?
    private(set) var sectionValue: String = "–"
    private(set) var sectionDetail: String = ""
    var showsDetail: Bool = false

    private(set) var moduleTemperatures: [ModuleType: (text: String, color: NSColor)] = [:]
    var temperaturesChanged: (() -> Void)?
    private let modules: [String: ModuleType] = ["CPU": .CPU, "GPU": .GPU, "SSD": .disk, "Battery": .battery, "RAM": .RAM]

    private var tiles: [String: BentoTile] = [:]
    private let order = ["CPU", "GPU", "SSD", "Battery"]
    /// The bar runs from a cool idle to the point where the chip throttles.
    private let scale: ClosedRange<Double> = 30...105

    init() {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .width
        self.spacing = 8
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setup(_ sensors: [Sensor_p]?) {
        guard let sensors else { return }
        let readings = self.readings(sensors)
        self.subviews.forEach { $0.removeFromSuperview() }
        self.tiles = [:]
        let names = self.order.filter { readings[$0] != nil }
        // Three fit side by side; four read better as two rows of two.
        let perRow = names.count == 4 ? 2 : 3
        stride(from: 0, to: names.count, by: perRow).forEach { start in
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            names[start..<Swift.min(start + perRow, names.count)].forEach { name in
                let tile = BentoTile(symbol: "thermometer.medium", color: .controlAccentColor, title: name, size: .compact)
                tile.toolTip = "Show all sensors"
                row.addArrangedSubview(tile)
                self.tiles[name] = tile
            }
            self.addArrangedSubview(row)
        }
        self.show(readings)
    }

    func usageCallback(_ sensors: [Sensor_p]) {
        let readings = self.readings(sensors)
        DispatchQueue.main.async {
            self.show(readings)
        }
    }

    private func readings(_ sensors: [Sensor_p]) -> [String: Double] {
        let temperatures = sensors.filter { $0.type == .temperature && !$0.isComputed && $0.value > 0 && $0.value < 130 }
        var result: [String: Double] = [:]
        if let value = temperatures.filter({ $0.group == .GPU }).map({ $0.value }).max() { result["GPU"] = value }
        if let value = temperatures.filter({ $0.group == .CPU }).map({ $0.value }).max() { result["CPU"] = value }
        if let value = temperatures.first(where: { $0.name == "NAND" })?.value { result["SSD"] = value }
        // "Battery" on Intel, "Battery 1" and "Battery 2" on Apple silicon: the warmest cell counts.
        if let value = temperatures.filter({ $0.name.hasPrefix("Battery") }).map({ $0.value }).max() { result["Battery"] = value }
        // Only lent to the memory tile; it gets no tile of its own.
        if let value = temperatures.filter({ $0.name.hasPrefix("Memory") }).map({ $0.value }).max() { result["RAM"] = value }
        return result
    }

    /// Calm until it is warm, then the system's warning colours.
    private func color(_ value: Double) -> NSColor {
        value >= 95 ? .systemRed : value >= 85 ? .systemOrange : .controlAccentColor
    }

    private func text(_ value: Double) -> String {
        temperature(value).replacingOccurrences(of: "C", with: "").replacingOccurrences(of: "F", with: "")
    }

    private func show(_ readings: [String: Double]) {
        var shared: [ModuleType: (text: String, color: NSColor)] = [:]
        readings.forEach { name, value in
            guard let module = self.modules[name] else { return }
            shared[module] = (temperature(value), value >= 85 ? self.color(value) : .secondaryLabelColor)
        }
        let changed = shared.mapValues { $0.text } != self.moduleTemperatures.mapValues { $0.text }
        self.moduleTemperatures = shared
        self.temperaturesChanged?()
        if changed {
            NotificationCenter.default.post(name: .combinedReadings, object: nil)
        }
        if self.window?.isVisible ?? true {
            readings.forEach { name, value in
                guard let tile = self.tiles[name] else { return }
                tile.value.stringValue = self.text(value)
                tile.bar.fraction = Swift.max(0.04, (value - self.scale.lowerBound) / (self.scale.upperBound - self.scale.lowerBound))
                tile.bar.color = self.color(value)
                tile.glyph.contentTintColor = value >= 85 ? self.color(value) : .secondaryLabelColor
            }
        }
        guard let hottest = readings.filter({ $0.key == "GPU" || $0.key == "CPU" }).max(by: { $0.value < $1.value }) else { return }
        let value = temperature(hottest.value)
        let detail = "\(hottest.key) is hottest"
        if value != self.sectionValue || detail != self.sectionDetail {
            self.sectionValue = value
            self.sectionDetail = detail
            self.sectionChanged?()
        }
    }
}
