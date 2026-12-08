//
//  popup.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 11/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public final class PopupCache<T> {
    public var value: T?
    public var initialized: Bool = false
    
    public init() {}
    
    public func apply(_ value: T, visible: Bool, render: (T) -> Void) {
        self.value = value
        if visible || !self.initialized {
            render(value)
            self.initialized = true
        }
    }
    
    public func replay(render: (T) -> Void) {
        if let v = self.value { render(v) }
    }
}

/// How the Liquid Glass behind popups looks. One setting for every popup that uses glass.
public enum GlassAppearance {
    public static let changed = Notification.Name("glassAppearanceChanged")
    public static let styles: [KeyValue_t] = [
        KeyValue_t(key: "regular", value: "Regular"),
        KeyValue_t(key: "clear", value: "Clear")
    ]
    
    /// "regular" is frosted and readable, "clear" lets much more of the background through.
    public static var style: String {
        get { Store.shared.string(key: "Glass_style", defaultValue: "regular") }
        set { Store.shared.set(key: "Glass_style", value: newValue) }
    }
    /// 0...100: how strongly the glass is tinted towards the window colour. 0 is bare glass.
    public static var tint: Int {
        get { min(max(Store.shared.int(key: "Glass_tint", defaultValue: 0), 0), 100) }
        set { Store.shared.set(key: "Glass_tint", value: min(max(newValue, 0), 100)) }
    }
}

public protocol Popup_p: NSView {
    var keyboardShortcut: [UInt16] { get }
    var sizeCallback: ((NSSize) -> Void)? { get set }
    
    func settings() -> NSView?
    
    func appear()
    func disappear()
    func setKeyboardShortcut(_ binding: [UInt16])
}

open class PopupWrapper: NSStackView, Popup_p {
    public var title: String
    public var contentLoaded: Bool = false
    public var keyboardShortcut: [UInt16] = []
    open var sizeCallback: ((NSSize) -> Void)? = nil
    
    public init(_ typ: ModuleType, frame: NSRect) {
        self.title = typ.stringValue
        self.keyboardShortcut = Store.shared.array(key: "\(typ.stringValue)_popup_keyboardShortcut", defaultValue: []) as? [UInt16] ?? []
        
        super.init(frame: frame)
    }
    
    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    // build popup content before measuring the window
    public final func prepareForDisplay() {
        guard !self.contentLoaded else { return }
        self.contentLoaded = true
        self.loadContent()
        self.layoutSubtreeIfNeeded()
        self.appear()
        self.sizeCallback?(self.frame.size)
    }
    
    // release popup controls while keeping cached readings
    public final func releaseContent() {
        guard self.contentLoaded else { return }
        self.contentLoaded = false
        self.arrangedSubviews.forEach { self.removeArrangedSubview($0) }
        self.subviews.forEach { $0.removeFromSuperview() }
        self.unloadContent()
    }
    
    open func loadContent() {}
    open func unloadContent() {}
    
    open func settings() -> NSView? { return nil }
    open func appear() {}
    open func disappear() {}
    
    open func setKeyboardShortcut(_ binding: [UInt16]) {
        self.keyboardShortcut = binding
        Store.shared.set(key: "\(self.title)_popup_keyboardShortcut", value: binding)
    }
    
    public func resizeToFitContent() {
        let translatesAutoresizingMask = self.translatesAutoresizingMaskIntoConstraints
        self.translatesAutoresizingMaskIntoConstraints = false
        let h = self.fittingSize.height
        let resized = self.frame.size.height != h
        if resized {
            self.setFrameSize(NSSize(width: self.frame.width, height: h))
        }
        self.translatesAutoresizingMaskIntoConstraints = translatesAutoresizingMask
        if resized {
            self.sizeCallback?(self.frame.size)
        }
    }
    
    public func addSection(_ view: NSView, at index: Int? = nil) {
        self.insertArrangedSubview(view, at: index ?? self.arrangedSubviews.count)
        view.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
    }
    
    public func apply<T>(_ value: T, to cache: PopupCache<T>, render: @escaping (T) -> Void) {
        DispatchQueue.main.async {
            if !self.contentLoaded {
                cache.value = value
                return
            }
            cache.apply(value, visible: self.window?.isVisible ?? false, render: render)
        }
    }
    
    public func replay<T>(_ cache: PopupCache<T>, render: (T) -> Void) {
        cache.replay(render: render)
    }
}

public class PopupWindow: NSPanel, NSWindowDelegate {
    private let viewController: PopupViewController
    internal var locked: Bool = false {
        didSet {
            self.viewController.setCloseButton(self.locked)
        }
    }
    internal var openedBy: widget_t? = nil
    /// Set by a popup that opens other popups beside itself and decides for itself when to close.
    public var staysOpenBesidePopups: Bool = false
    
    public init(title: String, module: ModuleType, view: Popup_p?, visibilityCallback: @escaping (_ state: Bool) -> Void) {
        self.viewController = PopupViewController(module: module)
        self.viewController.setup(title: title, view: view)
        
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: self.viewController.view.frame.width,
                height: self.viewController.view.frame.height
            ),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        
        self.viewController.visibilityCallback = { [weak self] state in
            if !state {
                self?.locked = false
            }
            visibilityCallback(state)
        }
        
        self.title = title
        self.titleVisibility = .hidden
        self.contentViewController = self.viewController
        self.titlebarAppearsTransparent = true
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.collectionBehavior = .moveToActiveSpace
        self.backgroundColor = .clear
        self.hasShadow = true
        self.setIsVisible(false)
        self.delegate = self
    }
    
    /// Puts content that was shown elsewhere back into this window.
    internal func reattach(_ view: Popup_p) {
        self.viewController.setup(title: self.title, view: view)
    }
    
    /// Popover material and the standard headline size, for popups laid out as cards.
    public func useSystemStyle() {
        self.viewController.useSystemStyle()
    }
    
    public func show(at origin: NSPoint) {
        self.setFrameOrigin(origin)
        self.locked = false
        self.orderFrontRegardless()
        self.makeKey()
    }
    
    public func windowWillMove(_ notification: Notification) {
        self.locked = true
    }
    
    public func windowDidResignKey(_ notification: Notification) {
        guard !self.staysOpenBesidePopups else { return }
        self.dismissIfUnlocked()
    }
    
    public func dismissIfUnlocked() {
        guard !self.locked else { return }
        
        self.setIsVisible(false)
    }
}

internal class PopupViewController: NSViewController {
    fileprivate var visibilityCallback: (_ state: Bool) -> Void = {_ in }
    private var popup: PopupView
    
    public init(module: ModuleType) {
        self.popup = PopupView(frame: NSRect(
            x: 0,
            y: 0,
            width: Constants.Popup.width + (Constants.Popup.margins * 2),
            height: Constants.Popup.height+Constants.Popup.headerHeight
        ), module: module)
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        self.view = self.popup
    }
    
    override func viewWillAppear() {
        super.viewWillAppear()
        
        self.popup.appear()
        self.visibilityCallback(true)
        NotificationCenter.default.post(name: .popupVisibilityChanged, object: nil, userInfo: ["state": true])
    }
    
    override func viewWillDisappear() {
        super.viewWillDisappear()
        
        self.popup.disappear()
        self.visibilityCallback(false)
        NotificationCenter.default.post(name: .popupVisibilityChanged, object: nil, userInfo: ["state": false])
    }
    
    fileprivate func setup(title: String, view: Popup_p?) {
        self.title = title
        self.popup.setTitle(title)
        self.popup.setView(view)
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        self.popup.setCloseButton(state)
    }
    
    fileprivate func useSystemStyle() {
        self.popup.useSystemStyle()
    }
}

internal class PopupView: NSView {
    private var view: Popup_p? = nil
    
    private var foreground: NSVisualEffectView
    private var background: NSView
    
    private let header: HeaderView
    private let body: NSScrollView
    
    override var intrinsicContentSize: CGSize {
        return CGSize(width: self.frame.width, height: self.frame.height)
    }
    private var windowHeight: CGFloat?
    private var containerHeight: CGFloat?
    private var glass: NSView?
    
    init(frame: NSRect, module: ModuleType) {
        self.header = HeaderView(frame: NSRect(
            x: 0,
            y: frame.height - Constants.Popup.headerHeight,
            width: frame.width,
            height: Constants.Popup.headerHeight
        ), module: module)
        self.body = NSScrollView(frame: NSRect(
            x: Constants.Popup.margins,
            y: Constants.Popup.margins,
            width: frame.width - Constants.Popup.margins*2,
            height: frame.height - self.header.frame.height - Constants.Popup.margins*2
        ))
        self.windowHeight = NSScreen.main?.visibleFrame.height
        self.containerHeight = self.body.documentView?.frame.height
        
        self.foreground = NSVisualEffectView(frame: frame)
        self.foreground.material = .titlebar
        self.foreground.blendingMode = .behindWindow
        self.foreground.state = .active
        self.foreground.wantsLayer = true
        self.foreground.layer?.backgroundColor = NSColor.red.cgColor
        self.foreground.layer?.cornerRadius = 6
        
        self.background = NSView(frame: frame)
        self.background.wantsLayer = true
        self.foreground.addSubview(self.background)
        
        super.init(frame: frame)
        
        self.body.drawsBackground = false
        self.body.translatesAutoresizingMaskIntoConstraints = true
        self.body.borderType = .noBorder
        self.body.hasVerticalScroller = true
        self.body.hasHorizontalScroller = false
        self.body.autohidesScrollers = true
        self.body.horizontalScrollElasticity = .none
        
        self.addSubview(self.foreground, positioned: .below, relativeTo: .none)
        self.addSubview(self.header)
        self.addSubview(self.body)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateLayer() {
        self.background.layer?.backgroundColor = self.isDarkMode ? .clear : NSColor.white.cgColor
    }
    
    fileprivate func setView(_ view: Popup_p?) {
        self.view = view
        
        var isScrollVisible: Bool = false
        var size: NSSize = NSSize(
            width: (view?.frame.width ?? Constants.Popup.width) + (Constants.Popup.margins*2),
            height: (view?.frame.height ?? 0) + Constants.Popup.headerHeight + (Constants.Popup.margins*2)
        )
        
        self.windowHeight = NSScreen.main?.visibleFrame.height // for height recalculate when appear/disappear
        self.containerHeight = self.body.documentView?.frame.height // for scroll diff calculation
        if let screenHeight = NSScreen.main?.visibleFrame.height, size.height > screenHeight {
            size.height = screenHeight - Constants.Widget.height
            isScrollVisible = true
        }
        if let screenWidth = NSScreen.main?.visibleFrame.width, size.width > screenWidth {
            size.width = screenWidth
        }
        
        self.setFrameSize(size)
        self.foreground.setFrameSize(size)
        self.background.setFrameSize(size)
        self.resizeBody(size, scrollVisible: isScrollVisible)
        self.header.setWidth(size.width)
        self.header.setFrameOrigin(NSPoint(x: 0, y: size.height - Constants.Popup.headerHeight))
        
        if let view = view {
            self.body.documentView = view
            view.sizeCallback = { [weak self] size in
                self?.recalculateHeight(size)
            }
        }
    }
    
    fileprivate func setTitle(_ newTitle: String) {
        self.header.setTitle(newTitle)
    }
    
    @objc private func applyGlassAppearance() {
        guard #available(macOS 26.0, *), let glass = self.glass as? NSGlassEffectView else { return }
        glass.style = GlassAppearance.style == "clear" ? .clear : .regular
        let strength = CGFloat(GlassAppearance.tint) / 100
        glass.tintColor = strength <= 0 ? nil : NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return (dark ? NSColor.black : NSColor.white).withAlphaComponent(strength)
        }
    }
    
    /// Liquid Glass behind the whole popup on macOS 26 and later, the popover material before that.
    /// Only the backdrop is glass: the cards inside are content and keep plain fills.
    fileprivate func useSystemStyle() {
        self.header.useHeadline()
        if #available(macOS 26.0, *) {
            guard self.glass == nil else { return }
            let glass = NSGlassEffectView(frame: self.bounds)
            glass.style = .regular
            glass.cornerRadius = 16
            glass.autoresizingMask = [.width, .height]
            self.addSubview(glass, positioned: .below, relativeTo: self.foreground)
            self.foreground.isHidden = true
            self.glass = glass
            self.applyGlassAppearance()
            NotificationCenter.default.addObserver(self, selector: #selector(self.applyGlassAppearance), name: GlassAppearance.changed, object: nil)
        } else {
            self.foreground.material = .popover
        }
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        self.header.setCloseButton(state)
    }
    
    internal func appear() {
        self.view?.appear()
        
        self.display()
        self.body.subviews.first?.display()
        
        if let screenHeight = NSScreen.main?.visibleFrame.height, let size = self.body.documentView?.frame.size {
            if screenHeight != self.windowHeight {
                self.recalculateHeight(size)
            }
        }
        
        if let documentView = self.body.documentView {
            documentView.scroll(NSPoint(x: 0, y: documentView.bounds.size.height))
        }
    }
    internal func disappear() {
        self.view?.disappear()
        (self.view as? PopupWrapper)?.releaseContent()
    }
    
    private func recalculateHeight(_ size: NSSize) {
        var isScrollVisible: Bool = false
        var windowSize: NSSize = NSSize(
            width: size.width + (Constants.Popup.margins*2),
            height: size.height + Constants.Popup.headerHeight + (Constants.Popup.margins*2)
        )
        let h0 = self.containerHeight ?? 0
        
        self.windowHeight = NSScreen.main?.visibleFrame.height // for height recalculate when appear/disappear
        self.containerHeight = self.body.documentView?.frame.height // for scroll diff calculation
        if let screenHeight = NSScreen.main?.visibleFrame.height, windowSize.height > screenHeight {
            windowSize.height = screenHeight - Constants.Widget.height
            isScrollVisible = true
        }
        if let screenWidth = NSScreen.main?.visibleFrame.width, windowSize.width > screenWidth {
            windowSize.width = screenWidth
        }
        
        self.window?.setContentSize(windowSize)
        self.foreground.setFrameSize(windowSize)
        self.background.setFrameSize(windowSize)
        self.resizeBody(windowSize, scrollVisible: isScrollVisible)
        self.header.setWidth(windowSize.width)
        self.header.setFrameOrigin(NSPoint(
            x: self.header.frame.origin.x,
            y: self.body.frame.height + (Constants.Popup.margins*2)
        ))
        
        if let documentView = self.body.documentView {
            let diff = h0 - (self.body.documentView?.frame.height ?? 0)
            documentView.scroll(NSPoint(
                x: 0,
                y: self.body.documentVisibleRect.origin.y - (diff < 0 ? diff : 0)
            ))
        }
    }
    
    private func resizeBody(_ windowSize: NSSize, scrollVisible: Bool) {
        let offset: CGFloat = scrollVisible ? 20 : 0
        let isRTL = self.body.userInterfaceLayoutDirection == .rightToLeft
        self.body.frame = NSRect(
            x: Constants.Popup.margins - (isRTL ? offset : 0),
            y: Constants.Popup.margins,
            width: windowSize.width - (Constants.Popup.margins*2) + offset,
            height: windowSize.height - Constants.Popup.headerHeight - (Constants.Popup.margins*2)
        )
    }
}

internal class HeaderView: NSStackView {
    private var titleView: NSTextField? = nil
    private var activityButton: NSButton?
    private var menuBarButton: NSButton?
    private var dragStart: NSEvent?
    
    private var title: String = ""
    private var isCloseAction: Bool = false
    private var titleWidth: NSLayoutConstraint?
    private var sideWidth: CGFloat = 0
    
    /// Follows a popup whose content is wider or narrower than the standard one.
    fileprivate func setWidth(_ width: CGFloat) {
        guard width != self.frame.width else { return }
        self.setFrameSize(NSSize(width: width, height: self.frame.height))
        self.titleWidth?.constant = width - self.sideWidth
    }
    
    private let activityMonitor: URL?
    private let calendar: URL?
    private var module: ModuleType
    
    init(frame: NSRect, module: ModuleType) {
        self.module = module
        self.activityMonitor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
        self.calendar = URL(fileURLWithPath: "/System/Applications/Calendar.app")
        
        super.init(frame: CGRect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height))
        
        self.orientation = .horizontal
        self.distribution = .gravityAreas
        self.spacing = 0
        
        let activity = NSButtonWithPadding()
        activity.frame = CGRect(x: 0, y: 0, width: 24, height: self.frame.height)
        activity.horizontalPadding = activity.frame.height - 24
        activity.bezelStyle = .regularSquare
        activity.translatesAutoresizingMaskIntoConstraints = false
        activity.imageScaling = .scaleNone
        activity.contentTintColor = .lightGray
        activity.isBordered = false
        activity.target = self
        activity.focusRingType = .none
        self.activityButton = activity
        self.setupActionButton()
        
        let title = NSTextField(frame: NSRect(x: 0, y: 0, width: frame.width/2, height: 18))
        title.isEditable = false
        title.isSelectable = false
        title.isBezeled = false
        title.wantsLayer = true
        title.textColor = .textColor
        title.backgroundColor = .clear
        title.canDrawSubviewsIntoLayer = true
        title.alignment = .center
        title.font = NSFont.systemFont(ofSize: 16, weight: .regular)
        title.stringValue = ""
        self.titleView = title
        
        let settings = NSButtonWithPadding()
        settings.frame = CGRect(x: 0, y: 0, width: 24, height: self.frame.height)
        settings.horizontalPadding = activity.frame.height - 24
        settings.bezelStyle = .regularSquare
        settings.translatesAutoresizingMaskIntoConstraints = false
        settings.imageScaling = .scaleNone
        settings.image = iconFromSymbol(name: "slider.horizontal.3", scale: .large)
        settings.contentTintColor = .lightGray
        settings.isBordered = false
        settings.action = #selector(self.openSettings)
        settings.target = self
        settings.toolTip = localizedString("Settings")
        settings.focusRingType = .none
        
        let menuBar = NSButtonWithPadding()
        menuBar.frame = CGRect(x: 0, y: 0, width: 24, height: self.frame.height)
        menuBar.horizontalPadding = activity.frame.height - 24
        menuBar.bezelStyle = .regularSquare
        menuBar.translatesAutoresizingMaskIntoConstraints = false
        menuBar.imageScaling = .scaleNone
        menuBar.contentTintColor = .lightGray
        menuBar.isBordered = false
        menuBar.action = #selector(self.showMenuBarMenu)
        menuBar.target = self
        menuBar.focusRingType = .none
        self.menuBarButton = menuBar
        self.updateMenuBarButton()
        
        self.addArrangedSubview(activity)
        self.addArrangedSubview(title)
        self.addArrangedSubview(menuBar)
        self.addArrangedSubview(settings)
        
        NotificationCenter.default.addObserver(self, selector: #selector(self.updateMenuBarButton), name: .toggleOneView, object: nil)
        
        self.sideWidth = activity.intrinsicContentSize.width + menuBar.intrinsicContentSize.width + settings.intrinsicContentSize.width
        let titleWidth = title.widthAnchor.constraint(equalToConstant: self.frame.width - self.sideWidth)
        titleWidth.isActive = true
        self.titleWidth = titleWidth
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self, name: .toggleOneView, object: nil)
    }
    
    override var mouseDownCanMoveWindow: Bool { false }
    
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        if let title = self.titleView, view === title {
            return self
        }
        return view
    }
    
    override func mouseDown(with event: NSEvent) {
        self.dragStart = event
    }
    
    override func mouseDragged(with event: NSEvent) {
        guard let start = self.dragStart, let popup = self.window as? PopupWindow else { return }
        self.dragStart = nil
        popup.locked = true
        popup.performDrag(with: start)
    }
    
    override func mouseUp(with event: NSEvent) {
        self.dragStart = nil
    }
    
    fileprivate func useHeadline() {
        self.titleView?.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    }
    
    fileprivate func setTitle(_ newTitle: String) {
        self.title = newTitle
        self.titleView?.stringValue = localizedString(newTitle)
    }
    
    private func setupActionButton() {
        guard let button = self.activityButton else { return }
        
        if self.isCloseAction {
            button.action = #selector(self.closePopup)
            button.image = iconFromSymbol(name: "xmark.circle.fill", scale: .xlarge)
            button.toolTip = localizedString("Close")
            return
        }
        
        if self.module == .clock {
            button.action = #selector(self.openCalendar)
            button.image = iconFromSymbol(name: "calendar", scale: .large)
            button.toolTip = localizedString("Open Calendar")
            return
        } else if self.module == .remote {
            button.action = #selector(self.openSystemStats)
            button.image = iconFromSymbol(name: "globe", scale: .large)
            button.toolTip = localizedString("Open System Stats")
            return
        }
        
        button.action = #selector(self.openActivityMonitor)
        button.image = iconFromSymbol(name: "waveform.path.ecg", scale: .large)
        button.toolTip = localizedString("Open Activity Monitor")
    }
    
    @objc func openActivityMonitor() {
        guard let app = self.activityMonitor else { return }
        if let tab = self.module.activityMonitorTab {
            UserDefaults(suiteName: "com.apple.ActivityMonitor")?.set(tab, forKey: "SelectedTab")
        }
        (self.window as? PopupWindow)?.dismissIfUnlocked()
        NSWorkspace.shared.open([], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    
    @objc func openCalendar() {
        guard let app = self.calendar else { return }
        (self.window as? PopupWindow)?.dismissIfUnlocked()
        NSWorkspace.shared.open([], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    
    @objc func openSystemStats() {
        guard let url = URL(string: "https://app.system-stats.com") else { return }
        (self.window as? PopupWindow)?.dismissIfUnlocked()
        NSWorkspace.shared.open(url)
    }
    
    @objc func openSettings() {
        (self.window as? PopupWindow)?.dismissIfUnlocked()
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": self.title])
    }
    
    @objc private func updateMenuBarButton() {
        self.menuBarButton?.image = iconFromSymbol(name: "menubar.rectangle", scale: .large)
        self.menuBarButton?.toolTip = localizedString("Menu bar")
    }
    
    /// Both ways of showing the modules in the menu bar, by name, with the current one ticked.
    @objc private func showMenuBarMenu(_ sender: NSButton) {
        let combined = MenuBarItems.combined
        let menu = NSMenu()
        menu.autoenablesItems = false
        [(title: "Separate menu bar items", one: false), (title: "One menu bar item", one: true)].forEach { option in
            let item = NSMenuItem(title: localizedString(option.title), action: #selector(self.setMenuBarItems), keyEquivalent: "")
            item.target = self
            item.tag = option.one ? 1 : 0
            item.state = option.one == combined ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.height + 4 : -4), in: sender)
    }
    
    @objc private func setMenuBarItems(_ sender: NSMenuItem) {
        let combined = sender.tag == 1
        guard combined != MenuBarItems.combined else { return }
        // The item this popup hangs from is about to be replaced, so the popup goes with it.
        (self.window as? PopupWindow)?.setIsVisible(false)
        MenuBarItems.setCombined(combined)
    }
    
    @objc private func closePopup() {
        self.window?.setIsVisible(false)
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        guard state != self.isCloseAction else { return }
        self.isCloseAction = state
        self.setupActionButton()
    }
}
