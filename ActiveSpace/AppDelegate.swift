import AppKit
import SwiftUI
import Combine
import ServiceManagement
import Sparkle
import IOKit.hid

// MARK: - Module-level hotkey state (required for C-compatible CGEvent tap callback)

private var _eventTap: CFMachPort?
private var _nextKeyCode: UInt16 = 0
private var _nextModifiers: CGEventFlags = []
private var _prevKeyCode: UInt16 = 0
private var _prevModifiers: CGEventFlags = []
private var _upKeyCode: UInt16 = 0
private var _upModifiers: CGEventFlags = []
private var _downKeyCode: UInt16 = 0
private var _downModifiers: CGEventFlags = []
private var _followKeyCode: UInt16 = 0
private var _followModifiers: CGEventFlags = []
private var _rowWidth: Int = 0
private var _switcherEnabled: Bool = false

/// Action dispatched from the tap callback back to the main thread.
private enum HotkeyAction { case next, prev, up, down, followToggle }
private var _hotkeyAction: HotkeyAction?

/// The mask of modifier flags we care about when matching shortcuts.
private let _modifierMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // Re-enable tap if the system disabled it (timeout / user-input flood)
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = _eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        if _switcherEnabled { SwitcherController.shared.handleTapReEnabled() }
        return Unmanaged.passUnretained(event)
    }

    let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    let fullFlags = event.flags
    let modFlags = fullFlags.intersection(_modifierMask)

    switch type {
    case .keyDown:
        if _nextKeyCode != 0 && keyCode == _nextKeyCode && modFlags == _nextModifiers {
            DispatchQueue.main.async { _hotkeyAction = .next; NotificationCenter.default.post(name: .activeSpaceHotkey, object: nil) }
            return nil
        }
        if _prevKeyCode != 0 && keyCode == _prevKeyCode && modFlags == _prevModifiers {
            DispatchQueue.main.async { _hotkeyAction = .prev; NotificationCenter.default.post(name: .activeSpaceHotkey, object: nil) }
            return nil
        }
        // Up/Down only intercept when grid mode is active. If the user has a
        // binding from a previous session but turned grid off, we let the
        // keystroke flow through to the system rather than silently no-op'ing.
        if _rowWidth >= 2 && _upKeyCode != 0 && keyCode == _upKeyCode && modFlags == _upModifiers {
            DispatchQueue.main.async { _hotkeyAction = .up; NotificationCenter.default.post(name: .activeSpaceHotkey, object: nil) }
            return nil
        }
        if _rowWidth >= 2 && _downKeyCode != 0 && keyCode == _downKeyCode && modFlags == _downModifiers {
            DispatchQueue.main.async { _hotkeyAction = .down; NotificationCenter.default.post(name: .activeSpaceHotkey, object: nil) }
            return nil
        }
        if _followKeyCode != 0 && keyCode == _followKeyCode && modFlags == _followModifiers {
            DispatchQueue.main.async { _hotkeyAction = .followToggle; NotificationCenter.default.post(name: .activeSpaceHotkey, object: nil) }
            return nil
        }
        if _switcherEnabled,
           SwitcherController.shared.handleKeyDown(keyCode: keyCode, flags: fullFlags) {
            return nil
        }
        return Unmanaged.passUnretained(event)

    case .flagsChanged:
        if _switcherEnabled,
           SwitcherController.shared.handleFlagsChanged(flags: fullFlags) {
            return nil
        }
        return Unmanaged.passUnretained(event)

    default:
        return Unmanaged.passUnretained(event)
    }
}

extension Notification.Name {
    fileprivate static let activeSpaceHotkey = Notification.Name("ActiveSpaceHotkey")
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate {

    // MARK: - Keep-alive agent

    private static let agentPlistName = "cc.jorviksoftware.ActiveSpace.agent.plist"
    private static let agentLabel     = "cc.jorviksoftware.ActiveSpace.agent"
    private var agentService: SMAppService { SMAppService.agent(plistName: Self.agentPlistName) }

    // MARK: - Drift observer + diagnostic monitor

    private var reconfigurationObserver: ReconfigurationObserver?
    private var driftMonitor: DriftMonitor?

    private var statusItem: NSStatusItem!
    /// Not private: the Settings panel lists one row per space, so it needs the
    /// count and updates live as spaces are added or removed.
    let observer = SpaceObserver()
    private var popover: NSPopover?
    private var missionControlLabels: MissionControlLabels?
    private var cancellables = Set<AnyCancellable>()
    let sparkleUserDriverDelegate = ActiveSpaceUserDriverDelegate()
    lazy var sparkleUpdater = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: sparkleUserDriverDelegate
    )

    // Shortcut state (mirrored to module-level vars for the tap callback)
    var nextKeyCode: UInt16 = 0   { didSet { _nextKeyCode = nextKeyCode } }
    var nextModifiers: NSEvent.ModifierFlags = [] { didSet { _nextModifiers = nextModifiers.cgEventFlags } }
    var prevKeyCode: UInt16 = 0   { didSet { _prevKeyCode = prevKeyCode } }
    var prevModifiers: NSEvent.ModifierFlags = [] { didSet { _prevModifiers = prevModifiers.cgEventFlags } }
    var upKeyCode: UInt16 = 0     { didSet { _upKeyCode = upKeyCode } }
    var upModifiers: NSEvent.ModifierFlags = [] { didSet { _upModifiers = upModifiers.cgEventFlags } }
    var downKeyCode: UInt16 = 0   { didSet { _downKeyCode = downKeyCode } }
    var downModifiers: NSEvent.ModifierFlags = [] { didSet { _downModifiers = downModifiers.cgEventFlags } }
    var followKeyCode: UInt16 = 0   { didSet { _followKeyCode = followKeyCode } }
    var followModifiers: NSEvent.ModifierFlags = [] { didSet { _followModifiers = followModifiers.cgEventFlags } }

    /// Conceptual grid row width. 0 = linear (default), ≥2 = grid mode active.
    /// Drives the popover layout and gates the Navigate Up / Navigate Down hotkeys.
    var rowWidth: Int = 0 { didSet { _rowWidth = rowWidth; updateEventTap() } }

    /// When true (default), Next/Previous (and grid Up/Down) wrap around at the
    /// ends — Next from the last space lands on the first, Previous from the
    /// first lands on the last. When false, the ends are a hard stop: the move
    /// is a no-op there.
    var wrapAround: Bool = true

    var switcherEnabled: Bool = false {
        didSet {
            _switcherEnabled = switcherEnabled
            SwitcherController.shared.setEnabled(switcherEnabled)
            if switcherEnabled && !oldValue {
                // AX is required by the forthcoming resolver; existing prompt is the feedback.
                SpaceSwitcher.ensureAccessibility()
            }
        }
    }

    /// Exposes the tap so JorvikShortcutRecorder can disable it during recording.
    var currentEventTap: CFMachPort? { _eventTap }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // There is no SwiftUI App to build a menu bar for us, so build one. It is
        // never drawn — an accessory app has no menu bar — but AppKit routes key
        // equivalents through it, which is what makes Command+Q quit and the
        // editing shortcuts work in the settings window's text fields.
        JorvikApplicationMenu.install()

        aslog("applicationDidFinishLaunching: NSScreen.screens.count=\(NSScreen.screens.count)")
        NSApp.setActivationPolicy(.accessory)

        // Register the keep-alive agent on first launch so the app survives
        // crashes and respawns after self-restart on drift events. If this
        // process wasn't started by launchd (user double-clicked the .app),
        // hand off so KeepAlive actually applies — launchd only monitors
        // processes it started itself.
        retireKeepAliveAgent()

        SpaceSwitcher.ensureAccessibility()
        loadShortcuts()
        republishHotkeys()
        updateEventTap()

        // Drift detection → diagnostic log. The launchd keep-alive agent
        // still provides crash-resilience respawn; the monitor just
        // classifies and logs drift events for future debugging.
        let reconfObserver = ReconfigurationObserver { [weak self] event in
            self?.driftMonitor?.handle(event: event)
        }
        let monitor = DriftMonitor(observer: reconfObserver)
        self.reconfigurationObserver = reconfObserver
        self.driftMonitor = monitor
        monitor.start()
        reconfObserver.start()

        // Pre-warm + pre-render icons for every currently-running regular app
        // so the first Switcher HUD draw after launch doesn't pay icon-service
        // and scale-down rendering costs on the main thread. Observe app
        // launches to keep the cache warm as new apps come online.
        AppIconCache.warmRunningApps()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            AppIconCache.warm(for: app)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Persist the item's menu-bar slot across launches (and let a user ⌘-drag stick).
        statusItem.autosaveName = "ActiveSpaceStatusItem"

        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        updateIcon()
        _ = sparkleUpdater  // forces lazy init so Sparkle starts at launch

        observer.$currentSpaceIndex
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        observer.$totalSpaces
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        observer.$currentSpaceUUID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        // A rename or the menu-bar toggle changes the icon without any space
        // changing. objectWillChange fires before the new value lands, so the
        // hop to the main queue is what makes updateIcon read the new one.
        SpaceNames.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        missionControlLabels = MissionControlLabels()

        NotificationCenter.default.publisher(for: .activeSpaceHotkey)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleHotkey() }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        aslog("Terminating")
    }

    // MARK: - Keep-alive agent

    /// Idempotently register the keep-alive agent on every launch.
    ///
    /// Take the old keep-alive agent out of launchd.
    ///
    /// ActiveSpace used to register a launchd agent whose only job was to
    /// respawn the app after DriftMonitor deliberately killed it. Nothing kills
    /// it any more, so nothing needs to bring it back, and Launch at Login
    /// (SMAppService.mainApp, in JorvikKit) covers starting it in the first
    /// place.
    ///
    /// Anyone upgrading still has the agent registered, and launchd would keep
    /// a record pointing at an app that never registers it again. Unregistering
    /// is harmless when it was never there.
    ///
    /// **The agent plist stays in the bundle, and must.** `SMAppService.agent`
    /// identifies the service by that plist, so removing the file makes the app
    /// unable to unregister its own agent: tried on 2026-09-16 and it failed
    /// with `SMAppServiceErrorDomain` code 22, "Invalid argument". Ship the
    /// file, never register it, and let this tidy up the old registration. It
    /// can go once no installed copy still has the agent.
    private func retireKeepAliveAgent() {
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        guard service.status != .notRegistered else { return }
        do {
            try service.unregister()
            aslog("Retired the old keep-alive agent (\(Self.agentPlistName))")
        } catch {
            aslog("Could not retire the keep-alive agent: \(error)")
        }
    }

    // MARK: - Event tap

    private var hasShownInputMonitoringAlert = false

    /// Does anything still need the keyboard tap?
    ///
    /// The tap is the only reason this app asks for Input Monitoring, so the
    /// honest thing is to want it only when a feature uses it. Since the macOS
    /// 27 rework that means: the space-aware Command-Tab, the grid's Navigate Up
    /// and Navigate Down, or Follow App Across Spaces. Previous and Next Space used
    /// to be here too; they are macOS's own shortcuts now.
    private var needsEventTap: Bool {
        if switcherEnabled { return true }
        if followKeyCode != 0 { return true }
        if rowWidth >= 2 && (upKeyCode != 0 || downKeyCode != 0) { return true }
        return false
    }

    /// Create or destroy the tap to match what is configured. Safe to call as
    /// often as you like; it only acts on a change.
    func updateEventTap() {
        if needsEventTap {
            setupEventTap()
        } else if _eventTap != nil {
            teardownEventTap()
        }
    }

    private func teardownEventTap() {
        guard let tap = _eventTap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        _eventTap = nil
        aslog("event tap torn down — nothing configured needs it, so Input Monitoring is not required")
    }

    private func setupEventTap() {
        guard _eventTap == nil else { return }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        // Tap location & position chosen to play nicely with keystroke
        // rewriters like HyperKey, Karabiner-Elements, and similar tools
        // that synthesize "Hyper" (shift+ctrl+opt+cmd) from a single
        // physical key. Those tools install their own taps and need to
        // see the raw event *before* we do so they can rewrite the
        // modifier flags. Originally we were at .cgSessionEventTap with
        // .headInsertEventTap — which placed us first in the chain at
        // an early-ish layer, before the rewriter's transform applied.
        // Result: a user hitting Caps Lock-bound-to-Hyper + Q would
        // give us the raw Caps-Lock + Q event (no match), then HyperKey
        // rewrote it to Hyper+Q for everyone downstream. The bindings
        // that DID work were real-modifier combos (cmd+opt+arrows, etc.)
        // that don't need rewriting.
        //
        // .cgAnnotatedSessionEventTap is the latest tap layer — after
        // HID-level rewriters and after session-level rewriters — so
        // by the time we see an event, every modifier-synthesising
        // tool has had its turn. .tailAppendEventTap puts us last in
        // our level's chain for the same reason (anyone else at this
        // level still runs first).
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: nil
        ) else {
            NSLog("ActiveSpace: Failed to create CGEventTap")

            // If Accessibility is granted but the tap still fails,
            // the user likely needs to grant Input Monitoring.
            if AXIsProcessTrusted() && !hasShownInputMonitoringAlert {
                hasShownInputMonitoringAlert = true
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Input Monitoring Required"
                    alert.informativeText = "ActiveSpace needs Input Monitoring permission to use keyboard shortcuts for space switching.\n\nPlease add ActiveSpace in System Settings \u{2192} Privacy & Security \u{2192} Input Monitoring, then relaunch."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "Open System Settings")
                    alert.addButton(withTitle: "Later")

                    if alert.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
                    }
                }
            }
            return
        }

        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        _eventTap = tap
    }

    // MARK: - Hotkey handling

    private func handleHotkey() {
        guard let action = _hotkeyAction else { return }
        _hotkeyAction = nil
        switch action {
        case .next: SpaceSwitcher.switchNext(rowWidth: rowWidth, wrap: wrapAround, observer: observer)
        case .prev: SpaceSwitcher.switchPrev(rowWidth: rowWidth, wrap: wrapAround, observer: observer)
        case .up:   SpaceSwitcher.switchUp(rowWidth: rowWidth, wrap: wrapAround, observer: observer)
        case .down: SpaceSwitcher.switchDown(rowWidth: rowWidth, wrap: wrapAround, observer: observer)
        case .followToggle: WindowFollow.toggle()
        }
    }

    // MARK: - Shortcut persistence

    private func loadShortcuts() {
        let d = UserDefaults.standard
        let nk = d.integer(forKey: "nextSpaceKeyCode")
        let nm = d.integer(forKey: "nextSpaceModifiers")
        if nk != 0 && nm != 0 {
            nextKeyCode = UInt16(nk)
            nextModifiers = NSEvent.ModifierFlags(rawValue: UInt(nm))
        }
        let pk = d.integer(forKey: "prevSpaceKeyCode")
        let pm = d.integer(forKey: "prevSpaceModifiers")
        if pk != 0 && pm != 0 {
            prevKeyCode = UInt16(pk)
            prevModifiers = NSEvent.ModifierFlags(rawValue: UInt(pm))
        }
        let uk = d.integer(forKey: "upSpaceKeyCode")
        let um = d.integer(forKey: "upSpaceModifiers")
        if uk != 0 && um != 0 {
            upKeyCode = UInt16(uk)
            upModifiers = NSEvent.ModifierFlags(rawValue: UInt(um))
        }
        let dk = d.integer(forKey: "downSpaceKeyCode")
        let dm = d.integer(forKey: "downSpaceModifiers")
        if dk != 0 && dm != 0 {
            downKeyCode = UInt16(dk)
            downModifiers = NSEvent.ModifierFlags(rawValue: UInt(dm))
        }
        let fk = d.integer(forKey: "followWindowKeyCode")
        let fm = d.integer(forKey: "followWindowModifiers")
        if fk != 0 && fm != 0 {
            followKeyCode = UInt16(fk)
            followModifiers = NSEvent.ModifierFlags(rawValue: UInt(fm))
        }
        rowWidth = d.integer(forKey: "rowWidth")           // 0 if absent
        switcherEnabled = d.bool(forKey: "switcherEnabled")
        // Absent key defaults to true (wrap), preserving the original behaviour.
        wrapAround = d.object(forKey: "wrapAround") as? Bool ?? true
    }

    /// Called after any shortcut changes: a binding cleared may have been the
    /// last thing keeping the tap alive.
    func saveShortcuts() {
        defer { updateEventTap() }
        let d = UserDefaults.standard
        d.set(Int(nextKeyCode), forKey: "nextSpaceKeyCode")
        d.set(Int(nextModifiers.rawValue), forKey: "nextSpaceModifiers")
        d.set(Int(prevKeyCode), forKey: "prevSpaceKeyCode")
        d.set(Int(prevModifiers.rawValue), forKey: "prevSpaceModifiers")
        d.set(Int(upKeyCode), forKey: "upSpaceKeyCode")
        d.set(Int(upModifiers.rawValue), forKey: "upSpaceModifiers")
        d.set(Int(downKeyCode), forKey: "downSpaceKeyCode")
        d.set(Int(downModifiers.rawValue), forKey: "downSpaceModifiers")
        d.set(Int(followKeyCode), forKey: "followWindowKeyCode")
        d.set(Int(followModifiers.rawValue), forKey: "followWindowModifiers")
        republishHotkeys()
    }

    /// Push the four space-switch bindings to the JorvikKit registry so
    /// ShortcutHUD can list them. Only emits entries the user has actually
    /// bound (keyCode != 0).
    func republishHotkeys() {
        var hotkeys: [JorvikHotkey] = []
        if nextKeyCode != 0 {
            hotkeys.append(JorvikHotkey(actionTitle: "Next Space",
                                        keyCode: nextKeyCode,
                                        modifiers: nextModifiers,
                                        activeContext: .anywhere))
        }
        if prevKeyCode != 0 {
            hotkeys.append(JorvikHotkey(actionTitle: "Previous Space",
                                        keyCode: prevKeyCode,
                                        modifiers: prevModifiers,
                                        activeContext: .anywhere))
        }
        if upKeyCode != 0 {
            hotkeys.append(JorvikHotkey(actionTitle: "Navigate Up",
                                        keyCode: upKeyCode,
                                        modifiers: upModifiers,
                                        activeContext: .anywhere))
        }
        if downKeyCode != 0 {
            hotkeys.append(JorvikHotkey(actionTitle: "Navigate Down",
                                        keyCode: downKeyCode,
                                        modifiers: downModifiers,
                                        activeContext: .anywhere))
        }
        if followKeyCode != 0 {
            hotkeys.append(JorvikHotkey(actionTitle: "Toggle Follow App Across Spaces",
                                        keyCode: followKeyCode,
                                        modifiers: followModifiers,
                                        activeContext: .anywhere))
        }
        JorvikHotkeyRegistry.publish(hotkeys)
    }

    func saveRowWidth() {
        UserDefaults.standard.set(rowWidth, forKey: "rowWidth")
    }

    func saveSwitcherEnabled() {
        defer { updateEventTap() }
        UserDefaults.standard.set(switcherEnabled, forKey: "switcherEnabled")
    }

    func saveWrapAround() {
        UserDefaults.standard.set(wrapAround, forKey: "wrapAround")
    }

    func nextShortcutDisplayString() -> String {
        guard nextKeyCode != 0 else { return "Not set" }
        return JorvikShortcutPanel.displayString(keyCode: nextKeyCode, modifiers: nextModifiers)
    }

    func prevShortcutDisplayString() -> String {
        guard prevKeyCode != 0 else { return "Not set" }
        return JorvikShortcutPanel.displayString(keyCode: prevKeyCode, modifiers: prevModifiers)
    }

    func upShortcutDisplayString() -> String {
        guard upKeyCode != 0 else { return "Not set" }
        return JorvikShortcutPanel.displayString(keyCode: upKeyCode, modifiers: upModifiers)
    }

    func downShortcutDisplayString() -> String {
        guard downKeyCode != 0 else { return "Not set" }
        return JorvikShortcutPanel.displayString(keyCode: downKeyCode, modifiers: downModifiers)
    }

    func followShortcutDisplayString() -> String {
        guard followKeyCode != 0 else { return "Not set" }
        return JorvikShortcutPanel.displayString(keyCode: followKeyCode, modifiers: followModifiers)
    }

    // MARK: - Click handling

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
            return
        }

        let count = observer.totalSpaces
        if count <= 1 {
            return
        } else if count == 2 {
            SpaceSwitcher.switchNext(rowWidth: rowWidth, observer: observer)
        } else {
            togglePopover(relativeTo: sender)
        }
    }

    // MARK: - Popover (3+ spaces)

    private func togglePopover(relativeTo button: NSView) {
        if let existing = popover, existing.isShown {
            existing.performClose(nil)
            return
        }

        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.contentViewController = NSHostingController(
            rootView: SpaceSelectorView(
                observer: observer, rowWidth: rowWidth,
                onSelect: { [weak self, weak p] index in
                    p?.performClose(nil)
                    guard let self else { return }
                    SpaceSwitcher.switchTo(index: index, observer: self.observer)
                },
                onRename: { [weak self, weak p] index in
                    p?.performClose(nil)
                    self?.renameSpace(index: index)
                }
            )
        )

        // Size the popover before showing it, or it lands in the wrong place.
        //
        // AppKit positions a popover from its content size, and an
        // NSHostingController has not produced one yet at `show` time: SwiftUI
        // lays out afterwards. The window then ends up the right size in the
        // wrong position, because the position was worked out from whatever
        // size AppKit assumed first.
        //
        // Measured 2026-09-23. A status item with a plain NSView content places
        // correctly; the identical popover with SwiftUI content lands at y=1069
        // against an anchor whose bottom edge is at y=1415. Forcing layout and
        // handing over `fittingSize` puts the top edge back on 1415 without
        // changing the window's size at all.
        //
        // Nothing to do with `preferredEdge`. That was tried, both ways, and
        // the placement did not move.
        if let content = p.contentViewController?.view {
            content.layoutSubtreeIfNeeded()
            p.contentSize = content.fittingSize
        }

        // Activate the app so the popover takes key focus — without this, as an
        // accessory-policy app we don't have focus, so .transient's native Escape
        // and outside-click handling is unreliable.
        NSApp.activate(ignoringOtherApps: true)

        // Diagnostic: the popover has been landing ~250 pt below the menu bar.
        // Log every input AppKit uses to place it, so the wrong one is visible
        // rather than guessed at.
        let inWindow = button.convert(button.bounds, to: nil)
        let onScreen = button.window?.convertToScreen(inWindow)
        aslog(String(format:
            "popover anchor: bounds=%.0f,%.0f %.0fx%.0f  inWindow=%.0f,%.0f %.0fx%.0f",
            button.bounds.origin.x, button.bounds.origin.y, button.bounds.width, button.bounds.height,
            inWindow.origin.x, inWindow.origin.y, inWindow.width, inWindow.height))
        aslog(String(format:
            "popover anchor: onScreen=%@  buttonWindow=%@  isFlipped=%@",
            onScreen.map { "\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.width))x\(Int($0.height))" } ?? "nil",
            button.window.map { "\(Int($0.frame.origin.x)),\(Int($0.frame.origin.y)) \(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "nil",
            button.isFlipped ? "true" : "false"))

        p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        p.contentViewController?.view.window?.makeKey()
        popover = p

        if let w = p.contentViewController?.view.window {
            aslog(String(format: "popover placed: %.0f,%.0f %.0fx%.0f  screen=%@",
                         w.frame.origin.x, w.frame.origin.y, w.frame.width, w.frame.height,
                         w.screen?.localizedName ?? "nil"))
        }

        // Observe THIS popover only, and drop the registration when it closes.
        // The previous version added an observer per popover and never removed
        // one, so handlePopoverClosed ran once per popover ever opened — visible
        // in the log as the same close reported three and four times over.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePopoverClosed),
            name: NSPopover.didCloseNotification,
            object: p
        )
    }

    @objc private func handlePopoverClosed(_ note: Notification) {
        if let closed = note.object {
            NotificationCenter.default.removeObserver(self,
                                                      name: NSPopover.didCloseNotification,
                                                      object: closed)
        }
        popover = nil
    }

    // MARK: - Renaming a space

    /// Asks for a new name for the space at `index` (1-based, visual order).
    /// The name is stored against the space's UUID, read now, so it stays on
    /// this space even if macOS reorders them while the alert is open.
    private func renameSpace(index: Int) {
        guard let space = observer.spaceInfo(forIndex: index) else { return }
        let names = SpaceNames.shared

        let alert = NSAlert()
        alert.messageText = "Rename Space \(index)"
        alert.informativeText = "Leave it empty to remove the name."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: names.name(for: space.uuid) ?? "")
        field.placeholderString = "Space \(index)"
        // Room for about thirty characters; NSAlert widens itself to fit.
        field.frame = NSRect(x: 0, y: 0, width: 240, height: field.intrinsicContentSize.height)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        names.setName(field.stringValue, for: space.uuid)
    }

    // MARK: - Context menu (right-click)

    private func showContextMenu() {
        let actions: [JorvikMenuBuilder.ActionItem] = [
            .init(
                title: "Check for Updates\u{2026}",
                action: #selector(checkForUpdates(_:)),
                target: self
            )
        ]
        let menu = JorvikMenuBuilder.buildMenu(
            appName: "ActiveSpace",
            aboutAction: #selector(openAbout),
            settingsAction: #selector(openSettings),
            target: self,
            actions: actions
        )
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc func checkForUpdates(_ sender: Any?) {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        sparkleUpdater.checkForUpdates(sender)
    }

    @objc private func openAbout() {
        JorvikAboutView.showWindow(
            appName: "ActiveSpace",
            repoName: "ActiveSpace",
            productPage: "utilities/activespace",
            credits: [
                JorvikCredit(
                    name: "Johannes Winkelmann",
                    contribution: L10n.string(
                        "credits.johannes",
                        defaultValue: "suggested the grid layout"
                    ),
                    url: URL(string: "https://github.com/winkj")
                )
            ]
        )
    }

    @objc private func openSettings() {
        JorvikSettingsView.showWindow(appName: "ActiveSpace") { [weak self] in
            guard let delegate = self else { return EmptyView().eraseToAnyView() }
            return ActiveSpaceSettingsContent(delegate: delegate).eraseToAnyView()
        }
    }

    // MARK: - Icon

    private func updateIcon() {
        let names = SpaceNames.shared
        let name = names.showInMenuBar ? observer.currentSpaceUUID.flatMap(names.name(for:)) : nil
        statusItem.button?.image = MenuBarIcon.image(for: observer.currentSpaceIndex, name: name)
    }
}

// MARK: - Sparkle user driver delegate

/// Keeps Sparkle's update UI visible across the whole session, including
/// when the user switches to another app mid-download. See KB:
/// `conventions/sparkle-integration.md` §6 for the rationale.
final class ActiveSpaceUserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    private var sessionObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var elevatedWindows: [(window: NSWindow, originalLevel: NSWindow.Level)] = []

    func standardUserDriverWillShowModalAlert() {
        logSnapshot("will show modal alert")
        bringForward()
        logSnapshotsAfterShowing("modal alert")
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        logSnapshot("will show update \(update.displayVersionString) (Sparkle shows it: \(handleShowingUpdate), user initiated: \(state.userInitiated))")
        startFocusGuard()
        bringForward()
        logSnapshotsAfterShowing("update")
    }

    func standardUserDriverWillFinishUpdateSession() {
        logSnapshot("update session finishing")
        stopFocusGuard()
    }

    // MARK: Diagnostics

    /// Where Sparkle's windows land, relative to the space the user is on.
    ///
    /// Added 2026-10-12 after an update window appeared on another space while
    /// Jonathan stayed on his. Two explanations were tested and refuted that
    /// day: no space was a full-screen one, and a window shown after he
    /// switched spaces mid-launch still came to the space he switched to. So
    /// this records what actually happens next time instead of guessing a
    /// third. Off unless `ActiveSpace.debugLogging` is on.
    private func logSnapshot(_ event: String) {
        guard debugLoggingIsOn else { return }
        let conn = CGSMainConnectionID()
        let windows = NSApp.windows.filter { $0.isVisible }.map { window -> String in
            let spaces = CGSCopySpacesForWindows(conn, 0x7, [window.windowNumber] as CFArray) as? [UInt64] ?? []
            return "#\(window.windowNumber) '\(window.title)' \(type(of: window)) level \(window.level.rawValue)"
                + " key \(window.isKeyWindow) on this space \(window.isOnActiveSpace) spaces \(spaces)"
        }
        aslog("sparkle: \(event); active space \(CGSGetActiveSpace(conn)), app active \(NSApp.isActive); "
              + (windows.isEmpty ? "no visible windows" : windows.joined(separator: " | ")))
    }

    /// The delegate is told before Sparkle shows its window, so the window may
    /// not exist yet when it is called. Look again once it has had time to.
    private func logSnapshotsAfterShowing(_ what: String) {
        guard debugLoggingIsOn else { return }
        for delay in [0.5, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.logSnapshot("\(what) +\(delay)s")
            }
        }
    }

    private func bringForward() {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        elevateAllWindows()
    }

    private func startFocusGuard() {
        guard sessionObserver == nil else { return }
        sessionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.logSnapshot("a window became key")
            self?.bringForward()
        }
        if debugLoggingIsOn, spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.logSnapshot("active space changed")
            }
        }
    }

    private func stopFocusGuard() {
        if let obs = sessionObserver {
            NotificationCenter.default.removeObserver(obs)
            sessionObserver = nil
        }
        if let obs = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            spaceObserver = nil
        }
        for entry in elevatedWindows {
            entry.window.level = entry.originalLevel
        }
        elevatedWindows.removeAll()
    }

    private func elevateAllWindows() {
        for window in NSApp.windows where window.isVisible && window.level == .normal {
            elevatedWindows.append((window, window.level))
            window.level = .floating
        }
    }
}

// MARK: - Helpers

private extension NSEvent.ModifierFlags {
    /// Convert AppKit modifier flags to CGEventFlags for the tap callback.
    var cgEventFlags: CGEventFlags {
        var result: CGEventFlags = []
        if contains(.command)  { result.insert(.maskCommand) }
        if contains(.control)  { result.insert(.maskControl) }
        if contains(.option)   { result.insert(.maskAlternate) }
        if contains(.shift)    { result.insert(.maskShift) }
        return result
    }
}

private extension View {
    func eraseToAnyView() -> AnyView { AnyView(self) }
}

// MARK: - Settings content

/// All ActiveSpace-specific Settings sections, hosted as a single SwiftUI
/// view so that `@State rowWidth` drives both the Stepper's label *and* the
/// conditional disclosure of the Navigate Up / Navigate Down shortcut recorders.
/// AppDelegate is not @ObservableObject, so without consolidating the
/// settings UI here, the closure passed to `JorvikSettingsView` would have
/// no way to react to changes.
private struct ActiveSpaceSettingsContent: View {

    let delegate: AppDelegate
    @State private var rowWidth: Int

    /// Input Monitoring has no system announcement, and inferring it from
    /// whether the listener exists is wrong whenever nothing needs the
    /// listener: the row then read "not granted" forever, however macOS was
    /// actually configured. This reads the permission itself, using the
    /// closure pattern JorvikKit documents for exactly this (the vendored
    /// watcher cannot import IOKit for every app in the estate).
    @StateObject private var inputMonitoring =
        JorvikPermissionWatcher {
            IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        }

    /// One row per real space, not per shortcut macOS could theoretically bind.
    /// Jonathan's call: do not list sixteen desktops at someone who has four.
    struct SpaceShortcut {
        let index: Int
        let status: MissionControlShortcuts.Status
        /// Ready means the popover can actually reach this space.
        var isReady: Bool {
            if case .enabled = status { return true }
            return false
        }
    }

    @State private var spaceShortcuts: [SpaceShortcut] = []
    @State private var moveLeft: MissionControlShortcuts.Status = .missing
    @State private var moveRight: MissionControlShortcuts.Status = .missing

    private func refreshSpaceShortcuts() {
        delegate.observer.refresh()
        spaceShortcuts = (1...max(1, delegate.observer.totalSpaces)).map {
            SpaceShortcut(index: $0, status: MissionControlShortcuts.status(forDesktop: $0))
        }
        moveLeft = MissionControlShortcuts.status(id: MissionControlShortcuts.moveLeftID)
        moveRight = MissionControlShortcuts.status(id: MissionControlShortcuts.moveRightID)
    }

    private var anythingMissing: Bool {
        spaceShortcuts.contains { !$0.isReady }
            || !isReady(moveLeft) || !isReady(moveRight)
    }

    private func isReady(_ s: MissionControlShortcuts.Status) -> Bool {
        if case .enabled = s { return true }
        return false
    }

    @ViewBuilder
    private func shortcutValue(_ status: MissionControlShortcuts.Status) -> some View {
        switch status {
        case .enabled(let binding):
            Text(binding.display)
                .foregroundStyle(.secondary)
        case .disabled(let binding):
            Text("\(binding.display) \u{2014} switched off in Mission Control")
                .foregroundStyle(.orange)
                .font(.caption)
        case .missing:
            Text("Not bound in Mission Control")
                .foregroundStyle(.orange)
                .font(.caption)
        }
    }

    init(delegate: AppDelegate) {
        self.delegate = delegate
        self._rowWidth = State(initialValue: delegate.rowWidth)
    }

    var body: some View {
        Group {
            Section("Switcher") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Space-aware Command-Tab", isOn: Binding(
                        get: { delegate.switcherEnabled },
                        set: { delegate.switcherEnabled = $0; delegate.saveSwitcherEnabled() }
                    ))
                    Text("Replaces native Command-Tab with a switcher that only shows apps with windows on the current space. Requires Accessibility (see Permissions below).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Grid") {
                VStack(alignment: .leading, spacing: 4) {
                    Stepper(value: $rowWidth, in: 0...12) {
                        Text(rowWidth == 0 ? "Row width: linear"
                                           : "Row width: \(rowWidth) per row")
                    }
                    .onChange(of: rowWidth) { _, newValue in
                        delegate.rowWidth = newValue
                        delegate.saveRowWidth()
                    }
                    Text("Lay out the popover as a grid of this width and enable the Navigate Up and Navigate Down keyboard shortcuts. Set to 0 for the original linear strip.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Navigation") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Wrap around at the ends", isOn: Binding(
                        get: { delegate.wrapAround },
                        set: { delegate.wrapAround = $0; delegate.saveWrapAround() }
                    ))
                    Text("On: Next from the last space jumps to the first, and Previous from the first jumps to the last. Off: stop at the ends, so Previous on the first space and Next on the last space do nothing.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            SpaceNamesSection(observer: delegate.observer)

            Section("Switching Spaces: Direct Select") {
                Text("ActiveSpace switches spaces by sending the keyboard shortcut macOS already has for each one, so macOS does the switching. Spaces without a shortcut cannot be reached from the popover.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if anythingMissing {
                    VStack(alignment: .leading, spacing: 4) {
                        // Centred. Trailing was tried and read as a pair with
                        // the Mission Control button below, which the two are
                        // not: this one writes the shortcuts, that one opens
                        // System Settings. The note under it stays left, where
                        // text reads from.
                        HStack {
                            Spacer()
                            Button("Set up the missing shortcuts") {
                                for row in spaceShortcuts where !row.isReady {
                                    MissionControlShortcuts.enableDesktop(row.index)
                                }
                                if !isReady(moveLeft) { MissionControlShortcuts.enableMoveLeft() }
                                if !isReady(moveRight) { MissionControlShortcuts.enableMoveRight() }
                                refreshSpaceShortcuts()
                            }
                            Spacer()
                        }
                        Text("Turns on the Mission Control shortcut for any space that has none, and for the two step shortcuts in Carousel below. Where macOS already knows a key, that key is kept; otherwise control plus the space number is used, which is macOS's own default.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(spaceShortcuts, id: \.index) { row in
                    HStack {
                        Text("Space \(row.index)")
                        Spacer()
                        shortcutValue(row.status)
                    }
                }
            }

            Section("Switching Spaces: Carousel") {
                // Leading, to match Direct Select above. This explains both rows
                // rather than either one, so it is not a row caption.
                Text("These two step one space at a time. ActiveSpace does not send them, it sends the shortcut for the space you picked, but they are listed here because they are how you move by hand.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                // Two separate children, not one VStack. A grouped Form gives
                // every child its own row container and draws the separator
                // between them; wrapping both in a VStack makes them one row
                // and the separator disappears.
                HStack {
                    Text("Move left a space")
                    Spacer()
                    shortcutValue(moveLeft)
                }
                HStack {
                    Text("Move right a space")
                    Spacer()
                    shortcutValue(moveRight)
                }
            }

            Section {
                // Trailing, so it reads as an action on the two sections above
                // rather than a list item starting a new one.
                //
                // Deliberately without a note. One was tried and removed: a
                // right-aligned button with a left-aligned caption underneath
                // throws the balance of the row off, and the button says what
                // it does.
                HStack {
                    Spacer()
                    Button("Open Mission Control shortcuts\u{2026}") {
                        MissionControlShortcuts.openKeyboardShortcutSettings()
                    }
                }
            }

            Section("ActiveSpace Shortcuts") {

                if rowWidth >= 2 {
                    JorvikShortcutRecorder(
                        label: "Navigate Up",
                        keyCode: Binding(
                            get: { delegate.upKeyCode },
                            set: { delegate.upKeyCode = $0 }
                        ),
                        modifiers: Binding(
                            get: { delegate.upModifiers },
                            set: { delegate.upModifiers = $0 }
                        ),
                        displayString: { delegate.upShortcutDisplayString() },
                        onChanged: { delegate.saveShortcuts() },
                        onClear: {
                            delegate.upKeyCode = 0
                            delegate.upModifiers = []
                            delegate.saveShortcuts()
                        },
                        eventTapToDisable: delegate.currentEventTap
                    )
                    JorvikShortcutRecorder(
                        label: "Navigate Down",
                        keyCode: Binding(
                            get: { delegate.downKeyCode },
                            set: { delegate.downKeyCode = $0 }
                        ),
                        modifiers: Binding(
                            get: { delegate.downModifiers },
                            set: { delegate.downModifiers = $0 }
                        ),
                        displayString: { delegate.downShortcutDisplayString() },
                        onChanged: { delegate.saveShortcuts() },
                        onClear: {
                            delegate.downKeyCode = 0
                            delegate.downModifiers = []
                            delegate.saveShortcuts()
                        },
                        eventTapToDisable: delegate.currentEventTap
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                JorvikShortcutRecorder(
                    label: "Follow App Across Spaces",
                    keyCode: Binding(
                        get: { delegate.followKeyCode },
                        set: { delegate.followKeyCode = $0 }
                    ),
                    modifiers: Binding(
                        get: { delegate.followModifiers },
                        set: { delegate.followModifiers = $0 }
                    ),
                    displayString: { delegate.followShortcutDisplayString() },
                    onChanged: { delegate.saveShortcuts() },
                    onClear: {
                        delegate.followKeyCode = 0
                        delegate.followModifiers = []
                        delegate.saveShortcuts()
                    },
                    eventTapToDisable: delegate.currentEventTap
                )
                Text("Pins the frontmost app's windows to every Mission Control space, the same effect as right-clicking the Dock icon and choosing Options, Assign To, All Desktops. Toggle off and the app returns to the space it was on when you first toggled it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

            }

            AccessibilityPermissionSettings(
                appName: "ActiveSpace",
                purpose: "switches spaces by sending a keystroke, and macOS only lets a trusted app do that, so it needs the full grant.",
                caption: "Always required. ActiveSpace switches spaces by sending a keystroke, and macOS only lets a trusted app do that."
            )

            Section("Input Monitoring") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Input Monitoring")
                        Spacer()
                        if inputMonitoring.isGranted {
                            Label("Granted", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        } else {
                            Button("Grant Access") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
                            }
                            .font(.caption)
                        }
                    }
                    Text("This row shows whether macOS lets ActiveSpace listen for keys. The listener itself is only created when the Switcher is on, or Follow App Across Spaces is bound, or grid layout is on with an up or down shortcut bound.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            refreshSpaceShortcuts()
            // A tap created before the grant failed and is not retried on its
            // own, so give it another chance whenever the panel comes up.
            delegate.updateEventTap()
        }
        // Someone can change these in System Settings while this panel is open,
        // so re-read whenever it comes back to the front rather than only once.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSpaceShortcuts()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshSpaceShortcuts()
        }
    }
}

// MARK: - Space names settings

/// One name field per space on the current display, the two opt-in places a
/// name can show, and any names whose space is not here right now.
private struct SpaceNamesSection: View {
    @ObservedObject var observer: SpaceObserver
    @ObservedObject private var names = SpaceNames.shared

    /// Names kept for spaces that are not on this display now. Kept rather
    /// than pruned, because a display change can bring the same UUID back.
    private var absent: [(uuid: String, name: String)] {
        let present = Set(observer.orderedSpaces.map(\.uuid))
        return names.names
            .filter { !present.contains($0.key) }
            .map { (uuid: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func binding(for uuid: String) -> Binding<String> {
        Binding(
            get: { names.name(for: uuid) ?? "" },
            set: { names.setName($0, for: uuid) }
        )
    }

    var body: some View {
        Section("Space Names") {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Show the name in the menu bar", isOn: $names.showInMenuBar)
                Text("The menu bar shows the space number and its name, such as 3 \u{00B7} Mail. A space without a name shows the number alone.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Show names in Mission Control", isOn: $names.showInMissionControl)
                Text("Draws each name over its Desktop caption in Mission Control. Requires Accessibility (see Permissions below).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(observer.orderedSpaces.enumerated()), id: \.element.uuid) { i, space in
                // A grouped Form lays a titled TextField out as a row itself,
                // label leading and field trailing, on one baseline. A
                // hand-built HStack of Text and a plain field sat the field
                // higher than its label and let a long name wrap out of the row.
                TextField("Space \(i + 1)", text: binding(for: space.uuid), prompt: Text("No name"))
                    .lineLimit(1)
            }

            ForEach(absent, id: \.uuid) { entry in
                HStack {
                    Text(entry.name)
                    Text("not present")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove") { names.removeName(for: entry.uuid) }
                        .font(.caption)
                }
            }
        }
    }
}
