//
//  portal.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 17/02/2023
//  Using Swift 5.0
//  Running on macOS 13.2
//
//  Copyright © 2023 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public protocol Portal_p: NSView {
    var name: String { get }
    var height: CGFloat { get }
}

/// A self-sizing block in the combined popup that is not a whole module.
public protocol CombinedSection_p: NSView {
    var sectionTitle: String { get }
    /// The one value shown for it in the list layout, and the line under its title.
    var sectionValue: String { get }
    var sectionDetail: String { get }
    /// Whether to show the extra content there is room for in the list layout.
    var showsDetail: Bool { get set }
    /// Called on the main queue when the value or the line changes.
    var sectionChanged: (() -> Void)? { get set }
}

/// A section whose temperatures can be shown on the other modules' tiles instead of in tiles of its own.
public protocol CombinedTemperatures_p: AnyObject {
    var moduleTemperatures: [ModuleType: (text: String, color: NSColor)] { get }
    /// Called on the main queue after every reading.
    var temperaturesChanged: (() -> Void)? { get set }
}

open class PortalWrapper: NSStackView, Portal_p {
    public var name: String
    public var height: CGFloat
    
    private let header: PortalHeader
    public let body: NSStackView
    
    public init(_ type: ModuleType, height: CGFloat = 100) {
        self.name = type.stringValue
        self.height = 20 + Constants.Popup.spacing + height
        
        self.header = PortalHeader(type.stringValue)
        self.body = {
            let view = NSStackView()
            
            view.orientation = .horizontal
            view.distribution = .fillEqually
            
            view.spacing = Constants.Popup.spacing*2
            view.edgeInsets = NSEdgeInsets(
                top: Constants.Popup.spacing,
                left: Constants.Popup.spacing,
                bottom: Constants.Popup.spacing,
                right: Constants.Popup.spacing
            )
            
            return view
        }()
        
        super.init(frame: .zero)
        
        self.orientation = .vertical
        self.alignment = .width
        self.spacing = Constants.Popup.spacing
        
        self.addArrangedSubview(self.header)
        self.addArrangedSubview(self.body)
        
        self.load()
        
        if self.body.subviews.isEmpty {
            self.body.addArrangedSubview(NSView())
        }
        
        self.heightAnchor.constraint(equalToConstant: self.height).isActive = true
        self.header.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        self.body.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        self.body.bottomAnchor.constraint(equalTo: self.bottomAnchor).isActive = true
    }
    
    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    open func load() {
        self.body.addArrangedSubview(NSView())
    }
}

public class PortalHeader: NSStackView {
    private let name: String
    
    public init(_ name: String) {
        self.name = name
        
        super.init(frame: NSRect.zero)
        self.heightAnchor.constraint(equalToConstant: 20).isActive = true
        
        let title = NSTextField()
        title.isEditable = false
        title.isSelectable = false
        title.isBezeled = false
        title.wantsLayer = true
        title.textColor = .textColor
        title.backgroundColor = .clear
        title.canDrawSubviewsIntoLayer = true
        title.alignment = .natural
        title.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        title.stringValue = localizedString(name)
        
        let settings = NSButton()
        settings.heightAnchor.constraint(equalToConstant: 18).isActive = true
        settings.bezelStyle = .regularSquare
        settings.translatesAutoresizingMaskIntoConstraints = false
        settings.imageScaling = .scaleProportionallyDown
        settings.image = iconFromSymbol(name: "gearshape.fill", scale: .medium)
        settings.contentTintColor = .lightGray
        settings.isBordered = false
        settings.action = #selector(self.openSettings)
        settings.target = self
        settings.toolTip = localizedString("Open module settings")
        settings.focusRingType = .none
        
        self.addArrangedSubview(title)
        self.addArrangedSubview(NSView())
        self.addArrangedSubview(settings)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    @objc private func openSettings() {
        self.window?.setIsVisible(false)
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": self.name])
    }
}

// MARK: - bento tiles

/// A thin horizontal bar filled to a share of its width.
public final class BentoBar: NSView {
    public var fraction: Double = 0 { didSet { self.needsDisplay = true } }
    public var color: NSColor = .controlAccentColor { didSet { self.needsDisplay = true } }
    
    public override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 4) }
    
    public override func draw(_ dirtyRect: NSRect) {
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

/// A symbol on a rounded, softly graded square, as in System Settings.
public final class BentoIcon: NSView {
    private let symbol: String
    private let color: NSColor
    
    public init(symbol: String, color: NSColor) {
        self.symbol = symbol
        self.color = color
        super.init(frame: .zero)
        self.widthAnchor.constraint(equalToConstant: 22).isActive = true
        self.heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: self.bounds, xRadius: 5.5, yRadius: 5.5)
        let top = self.color.blended(withFraction: 0.22, of: .white) ?? self.color
        NSGradient(starting: top, ending: self.color)?.draw(in: shape, angle: -90)
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium).applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        guard let image = NSImage(systemSymbolName: self.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        let size = image.size
        image.draw(in: NSRect(x: (self.bounds.width - size.width) / 2, y: (self.bounds.height - size.height) / 2, width: size.width, height: size.height))
    }
}

/// The rounded box every tile of the combined popup sits in. It brightens under the pointer.
open class BentoBox: NSView {
    public static let radius: CGFloat = 12
    private var hovered = false { didSet { if oldValue != self.hovered { self.needsDisplay = true } } }
    
    public override init(frame: NSRect) {
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.cornerRadius = Self.radius
        self.layer?.cornerCurve = .continuous
    }
    
    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    open override var wantsUpdateLayer: Bool { true }
    open override func updateLayer() {
        self.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(self.hovered ? 0.11 : 0.06).cgColor
    }
    
    open override func updateTrackingAreas() {
        super.updateTrackingAreas()
        self.trackingAreas.forEach { self.removeTrackingArea($0) }
        self.addTrackingArea(NSTrackingArea(rect: self.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    
    open override func mouseEntered(with event: NSEvent) { self.hovered = true }
    open override func mouseExited(with event: NSEvent) { self.hovered = false }
    open override func viewDidHide() {
        super.viewDidHide()
        self.hovered = false
    }
}

/// One reading as a tile: what it is, a large value and a bar.
public final class BentoTile: BentoBox {
    public enum Size {
        /// A whole row: icon and name on the left, the value on the right.
        case wide
        /// Half a row: icon and name, then the value.
        case regular
        /// A third of a row: a small symbol and name, then the value.
        case compact
    }
    
    public let bar = BentoBar()
    public let value = LabelField("")
    /// The small symbol of a compact tile, tinted by the caller.
    public let glyph = NSImageView()
    /// A second, smaller reading beside the value, such as the module's temperature.
    private let note = LabelField("")
    private let noteGlyph = NSImageView()
    private var noteWidth: NSLayoutConstraint?
    private lazy var noteView: NSStackView = {
        self.noteGlyph.image = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "Temperature")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        self.noteGlyph.contentTintColor = .secondaryLabelColor
        self.noteGlyph.imageScaling = .scaleNone
        self.noteGlyph.translatesAutoresizingMaskIntoConstraints = false
        self.noteGlyph.widthAnchor.constraint(equalToConstant: 9).isActive = true
        self.noteGlyph.heightAnchor.constraint(equalToConstant: 15).isActive = true
        self.note.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        self.note.textColor = .secondaryLabelColor
        let view = NSStackView(views: [self.noteGlyph, self.note])
        view.orientation = .horizontal
        view.alignment = .centerY
        view.spacing = 2
        self.note.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.noteWidth = self.note.widthAnchor.constraint(equalToConstant: 30)
        self.noteWidth?.isActive = true
        view.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.isHidden = true
        return view
    }()
    private let action: (() -> Void)?
    
    public init(symbol: String, color: NSColor, title: String, size: Size, action: (() -> Void)? = nil) {
        self.action = action
        super.init(frame: .zero)
        
        let name = LabelField(title)
        name.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        name.textColor = .secondaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Show details")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        
        self.value.font = NSFont.monospacedDigitSystemFont(ofSize: size == .wide ? 22 : 20, weight: .semibold)
        self.value.textColor = .labelColor
        self.value.alignment = size == .wide ? .right : .left
        // Room for the widest reading, so a changing number never reflows the tile.
        self.value.widthAnchor.constraint(greaterThanOrEqualToConstant: size == .compact ? 54 : 62).isActive = true
        self.bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .width
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        let top = NSStackView()
        top.orientation = .horizontal
        top.alignment = .centerY
        switch size {
        case .wide:
            top.spacing = 8
            [BentoIcon(symbol: symbol, color: color), name, NSView(), self.noteView, self.value, chevron].forEach { top.addArrangedSubview($0) }
            content.addArrangedSubview(top)
        case .regular:
            top.spacing = 8
            [BentoIcon(symbol: symbol, color: color), name, NSView(), chevron].forEach { top.addArrangedSubview($0) }
            content.addArrangedSubview(top)
            content.addArrangedSubview(self.reading())
            content.setCustomSpacing(6, after: top)
        case .compact:
            top.spacing = 4
            self.glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            self.glyph.contentTintColor = color
            self.glyph.setContentHuggingPriority(.required, for: .horizontal)
            [self.glyph, name, NSView()].forEach { top.addArrangedSubview($0) }
            top.heightAnchor.constraint(equalToConstant: 14).isActive = true
            content.addArrangedSubview(top)
            content.addArrangedSubview(self.reading())
            content.setCustomSpacing(4, after: top)
        }
        content.addArrangedSubview(self.bar)
        self.addSubview(content)
        let inset: CGFloat = size == .compact ? 10 : 12
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: self.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -12)
        ])
        self.toolTip = "Show details"
    }
    
    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func reading() -> NSView {
        // No spacing: a half tile has just enough room for both readings at their widest.
        let row = NSStackView(views: [self.value, NSView(), self.noteView])
        row.orientation = .horizontal
        row.alignment = .lastBaseline
        row.spacing = 0
        return row
    }
    
    /// Shows the second reading, or hides it when there is none.
    public func setNote(_ text: String?, color: NSColor = .secondaryLabelColor) {
        self.noteView.isHidden = text == nil
        self.note.stringValue = text ?? ""
        // The label's own measure runs short of the drawn text, which then clips at the tile's edge.
        let width = ((text ?? "") as NSString).size(withAttributes: [.font: self.note.font as Any]).width
        self.noteWidth?.constant = ceil(width) + 4
        self.note.textColor = color
        self.noteGlyph.contentTintColor = color
    }
    
    public override func mouseDown(with event: NSEvent) {
        if let action = self.action {
            action()
        } else {
            super.mouseDown(with: event)
        }
    }
}
