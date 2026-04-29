import Cocoa
import IOKit
import IOKit.hid
import ServiceManagement

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Configuration
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

let kAppName = "M558 专用工具"
let kVendorID  = 1133   // Logitech
let kProductID = 45073  // Bluetooth Mouse M558
let kACPanUsagePage: UInt32 = 12   // Consumer
let kACPanUsage: UInt32     = 0x238 // AC Pan (horizontal scroll)
let kButtonUsagePage: UInt32 = 9   // HID Button page
let kMiddleButtonUsage: UInt32 = 3 // Middle button (Button 3)
var kCooldownInterval: TimeInterval = 0.2
/// Time window (seconds) to correlate IOHIDManager events with CGEventTap events
let kCorrelationWindow: TimeInterval = 0.1

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - M558 HID Monitor
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Monitors the M558 mouse via IOHIDManager for AC Pan (tilt) events.
/// When a tilt is detected, it records the direction and timestamp,
/// then triggers a desktop switch.
class M558Monitor {
    private var manager: IOHIDManager?
    private(set) var isDeviceConnected = false
    private(set) var lastTiltDirection: String?
    private(set) var lastTiltTime: Date = .distantPast

    var onTilt: ((String) -> Void)?
    var onDeviceConnected: (() -> Void)?
    var onDeviceDisconnected: (() -> Void)?
    var onMiddleButton: ((Bool) -> Void)?

    /// True while the M558 middle button is physically pressed.
    private(set) var isMiddleDown = false
    /// Timestamp of the most recent M558 middle-button HID event (down or up).
    private(set) var lastMiddleEventTime: Date = .distantPast

    func start() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        guard let manager = manager else { return }

        // Match only M558 by Vendor + Product ID
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: kVendorID,
            kIOHIDProductIDKey as String: kProductID
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        // Device connect/disconnect callbacks
        let matchCallback: IOHIDDeviceCallback = { context, result, sender, device in
            let monitor = Unmanaged<M558Monitor>.fromOpaque(context!).takeUnretainedValue()
            monitor.isDeviceConnected = true
            monitor.onDeviceConnected?()
        }
        let removeCallback: IOHIDDeviceCallback = { context, result, sender, device in
            let monitor = Unmanaged<M558Monitor>.fromOpaque(context!).takeUnretainedValue()
            monitor.isDeviceConnected = false
            monitor.onDeviceDisconnected?()
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, matchCallback, selfPtr)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, removeCallback, selfPtr)

        // Input value callback for AC Pan
        let inputCallback: IOHIDValueCallback = { context, result, sender, value in
            let element = IOHIDValueGetElement(value)
            let usagePage = IOHIDElementGetUsagePage(element)
            let usage = IOHIDElementGetUsage(element)

            if usagePage == kACPanUsagePage && usage == kACPanUsage {
                let intValue = IOHIDValueGetIntegerValue(value)
                if intValue != 0 {
                    let monitor = Unmanaged<M558Monitor>.fromOpaque(context!).takeUnretainedValue()
                    let direction = intValue > 0 ? "right" : "left"
                    monitor.lastTiltDirection = direction
                    monitor.lastTiltTime = Date()
                    monitor.onTilt?(direction)
                }
            } else if usagePage == kButtonUsagePage && usage == kMiddleButtonUsage {
                let monitor = Unmanaged<M558Monitor>.fromOpaque(context!).takeUnretainedValue()
                let pressed = IOHIDValueGetIntegerValue(value) != 0
                monitor.isMiddleDown = pressed
                monitor.lastMiddleEventTime = Date()
                monitor.onMiddleButton?(pressed)
            }
        }
        IOHIDManagerRegisterInputValueCallback(manager, inputCallback, selfPtr)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result == kIOReturnSuccess {
            // Check if device is already connected
            if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !devices.isEmpty {
                isDeviceConnected = true
                onDeviceConnected?()
            }
        }
    }

    func stop() {
        guard let manager = manager else { return }
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Scroll Event Suppressor
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Uses CGEventTap to suppress horizontal scroll events that originate
/// from the M558 (correlated by timing with IOHIDManager events),
/// and optionally reverses vertical scroll direction for discrete (mouse) scroll events.
class ScrollSuppressor {
    private var eventTap: CFMachPort?
    private weak var monitor: M558Monitor?
    var reverseVerticalScroll = false

    init(monitor: M558Monitor) {
        self.monitor = monitor
    }

    func start() -> Bool {
        let eventMask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else { return Unmanaged.passRetained(event) }
                let suppressor = Unmanaged<ScrollSuppressor>.fromOpaque(refcon).takeUnretainedValue()
                return suppressor.handleScrollEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        NSLog("[M558] ScrollSuppressor: tap started, reverseVerticalScroll=\(reverseVerticalScroll)")
        return true
    }

    private func handleScrollEvent(
        proxy: CGEventTapProxy, type: CGEventType, event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // Re-enable tap if it gets disabled
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passRetained(event)
        }

        guard type == .scrollWheel else {
            return Unmanaged.passRetained(event)
        }

        let deltaH = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)

        // Handle horizontal scroll: suppress if from M558 tilt
        if deltaH != 0 {
            if let monitor = monitor {
                let timeSinceTilt = Date().timeIntervalSince(monitor.lastTiltTime)
                if timeSinceTilt <= kCorrelationWindow {
                    return nil
                }
            }
        }

        // Handle vertical scroll reversal for discrete (mouse wheel) events only.
        // Continuous events come from trackpads — we leave those untouched.
        // Reference: Scroll Reverser (pilotmoon) uses the same isContinuous check.
        if reverseVerticalScroll {
            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous)
            if isContinuous == 0 {
                // This is a discrete mouse wheel event — reverse vertical scroll.
                // IMPORTANT: Set DeltaAxis1 first, because macOS internally
                // recomputes PointDeltaAxis1 and FixedPtDeltaAxis1 from it.
                // Then override PointDelta and FixedPtDelta with correct values.
                let axis1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
                let pointAxis1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
                let fixedPtAxis1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)

                event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -axis1)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixedPtAxis1)
                event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: -pointAxis1)
            }
        }

        return Unmanaged.passRetained(event)
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Middle-Click Pan Controller
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Implements "Universal Scroll" / pan-by-middle-button: while the M558
/// middle button (button 3) is held, mouse motion is converted into
/// continuous scroll-wheel events so the underlying view pans with the
/// gesture (mouse-down → page-down). A short press without meaningful
/// motion is passed through as a normal middle click so browser behaviors
/// like "open link in new tab" are preserved.
class MiddlePanController {
    private var eventTap: CFMachPort?
    private weak var monitor: M558Monitor?

    /// User toggle.
    var enabled = true
    /// Multiplier applied to mouse delta when generating scroll deltas.
    var sensitivity: Double = 2.0

    /// State machine.
    private enum State { case idle, armed, panning }
    private var state: State = .idle
    private var downPoint: CGPoint = .zero
    private var downTime: Date = .distantPast
    private var accumDx: CGFloat = 0
    private var accumDy: CGFloat = 0

    /// Threshold to escalate from `armed` to `panning`.
    private let kMoveThreshold: CGFloat = 5.0
    /// Max time for a press to still count as a "click" if no motion happened.
    private let kClickHoldTimeout: TimeInterval = 0.25

    init(monitor: M558Monitor) {
        self.monitor = monitor
    }

    func start() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else { return Unmanaged.passRetained(event) }
                let c = Unmanaged<MiddlePanController>.fromOpaque(refcon).takeUnretainedValue()
                return c.handle(proxy: proxy, type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            NSLog("[M558] MiddlePanController: tapCreate FAILED — Input Monitoring permission likely missing")
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        NSLog("[M558] MiddlePanController: tap started successfully")
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func handle(
        proxy: CGEventTapProxy, type: CGEventType, event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passRetained(event)
        }

        guard enabled else { return Unmanaged.passRetained(event) }

        switch type {
        case .otherMouseDown:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if button == 2 && isFromM558() {
                state = .armed
                downPoint = event.location
                downTime = Date()
                accumDx = 0
                accumDy = 0
                return nil // swallow, decide later
            }
            return Unmanaged.passRetained(event)

        case .otherMouseUp:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if button == 2 && state != .idle {
                let prevState = state
                state = .idle
                if prevState == .armed {
                    // Short press → synthesize a regular middle click.
                    synthesizeMiddleClick(at: downPoint)
                }
                return nil
            }
            return Unmanaged.passRetained(event)

        case .otherMouseDragged, .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            if state == .idle { return Unmanaged.passRetained(event) }
            let dx = CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = CGFloat(event.getIntegerValueField(.mouseEventDeltaY))

            if state == .armed {
                accumDx += dx
                accumDy += dy
                if hypot(accumDx, accumDy) >= kMoveThreshold ||
                   Date().timeIntervalSince(downTime) > kClickHoldTimeout {
                    state = .panning
                    // Flush accumulated motion as the first scroll burst.
                    postScroll(dx: accumDx, dy: accumDy)
                }
                // Pin cursor while armed/panning.
                CGWarpMouseCursorPosition(downPoint)
                return nil
            }

            // .panning
            postScroll(dx: dx, dy: dy)
            CGWarpMouseCursorPosition(downPoint)
            return nil

        default:
            return Unmanaged.passRetained(event)
        }
    }

    /// Decide if the just-seen middle-down originated from the M558.
    private func isFromM558() -> Bool {
        guard let m = monitor else { return false }
        if m.isMiddleDown { return true }
        return Date().timeIntervalSince(m.lastMiddleEventTime) <= kCorrelationWindow
    }

    private func postScroll(dx: CGFloat, dy: CGFloat) {
        // Mouse-down → content-down (natural / trackpad-like).
        let wheel1 = Int32((dy * CGFloat(sensitivity)).rounded())
        let wheel2 = Int32((dx * CGFloat(sensitivity)).rounded())
        if wheel1 == 0 && wheel2 == 0 { return }
        if let scroll = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: wheel1,
            wheel2: wheel2,
            wheel3: 0
        ) {
            scroll.post(tap: .cghidEventTap)
        }
    }

    private func synthesizeMiddleClick(at point: CGPoint) {
        // Post asynchronously to avoid re-entering the tap with our own event.
        DispatchQueue.main.async {
            let down = CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseDown,
                mouseCursorPosition: point,
                mouseButton: .center
            )
            let up = CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseUp,
                mouseCursorPosition: point,
                mouseButton: .center
            )
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Desktop Switcher
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

class DesktopSwitcher {
    private var lastSwitchTime: Date = .distantPast

    /// If true, "left" tilt switches to the right desktop and vice versa.
    var reverseDirection = false

    func switchDesktop(direction: String) {
        let now = Date()
        guard now.timeIntervalSince(lastSwitchTime) >= kCooldownInterval else { return }
        lastSwitchTime = now

        let effectiveDirection: String
        if reverseDirection {
            effectiveDirection = (direction == "left") ? "right" : "left"
        } else {
            effectiveDirection = direction
        }
        let keyCode = effectiveDirection == "left" ? 123 : 124
        let script = """
        tell application "System Events"
            key code \(keyCode) using control down
        end tell
        """

        DispatchQueue.global(qos: .userInteractive).async {
            var error: NSDictionary?
            if let appleScript = NSAppleScript(source: script) {
                appleScript.executeAndReturnError(&error)
            }
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - App Delegate (Menu Bar UI)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var launchAtLoginMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var reverseScrollMenuItem: NSMenuItem!
    private var reverseDesktopMenuItem: NSMenuItem!
    private var panToggleMenuItem: NSMenuItem!
    private var deviceMenuItem: NSMenuItem!

    private let hidMonitor = M558Monitor()
    private var scrollSuppressor: ScrollSuppressor!
    private var panController: MiddlePanController!
    private let desktopSwitcher = DesktopSwitcher()
    private var isEnabled = true
    private var switchCount = 0

    private let delayOptions: [(String, TimeInterval)] = [
        ("0.1s (极速)", 0.1),
        ("0.2s (默认)", 0.2),
        ("0.3s", 0.3),
        ("0.5s", 0.5),
    ]

    private let sensitivityOptions: [(String, Double)] = [
        ("1x (轻)", 1.0),
        ("2x (默认)", 2.0),
        ("3x (强)", 3.0),
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadSavedDelay()
        loadSavedReverseDesktop()
        setupMenuBar()
        setupHIDMonitor()
        setupScrollSuppressor()
        setupPanController()
        checkAccessibilityPermission()
    }

    private func loadSavedDelay() {
        let saved = UserDefaults.standard.double(forKey: "cooldownInterval")
        if saved > 0 {
            kCooldownInterval = saved
        }
    }

    private func loadSavedReverseScroll() {
        scrollSuppressor.reverseVerticalScroll = UserDefaults.standard.bool(forKey: "reverseVerticalScroll")
    }

    private func loadSavedReverseDesktop() {
        desktopSwitcher.reverseDirection = UserDefaults.standard.bool(forKey: "reverseDesktopDirection")
    }

    private func loadSavedPanSettings() {
        // Default enabled = true if key absent.
        if UserDefaults.standard.object(forKey: "panEnabled") != nil {
            panController.enabled = UserDefaults.standard.bool(forKey: "panEnabled")
        } else {
            panController.enabled = true
        }
        let saved = UserDefaults.standard.double(forKey: "panSensitivity")
        if saved > 0 {
            panController.sensitivity = saved
        }
    }

    // MARK: Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.title = "🖱️"
            button.toolTip = kAppName
        }

        let menu = NSMenu()
        menu.title = kAppName

        // App title
        let titleItem = NSMenuItem(title: kAppName, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        menu.addItem(NSMenuItem.separator())

        // Device status
        deviceMenuItem = NSMenuItem(title: "M558: 未连接", action: nil, keyEquivalent: "")
        deviceMenuItem.isEnabled = false
        menu.addItem(deviceMenuItem)

        // Status
        statusMenuItem = NSMenuItem(title: "状态: 运行中", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Toggle
        toggleMenuItem = NSMenuItem(title: "⏸ 暂停", action: #selector(toggleEnabled), keyEquivalent: "p")
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        // Delay submenu
        let delayMenu = NSMenu()
        for (index, option) in delayOptions.enumerated() {
            let item = NSMenuItem(title: option.0, action: #selector(selectDelay(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            if abs(kCooldownInterval - option.1) < 0.01 {
                item.state = .on
            }
            delayMenu.addItem(item)
        }
        let delayMenuItem = NSMenuItem(title: "⏱ 切换延迟", action: nil, keyEquivalent: "")
        delayMenuItem.submenu = delayMenu
        menu.addItem(delayMenuItem)

        // Reverse vertical scroll
        reverseScrollMenuItem = NSMenuItem(title: "🔄 反转滚动方向", action: #selector(toggleReverseScroll), keyEquivalent: "r")
        reverseScrollMenuItem.target = self
        reverseScrollMenuItem.state = .off  // will be updated after scrollSuppressor is created
        menu.addItem(reverseScrollMenuItem)

        // Reverse desktop switch direction
        reverseDesktopMenuItem = NSMenuItem(title: "🔄 反转桌面切换方向", action: #selector(toggleReverseDesktop), keyEquivalent: "d")
        reverseDesktopMenuItem.target = self
        reverseDesktopMenuItem.state = desktopSwitcher.reverseDirection ? .on : .off
        menu.addItem(reverseDesktopMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Middle-button pan
        panToggleMenuItem = NSMenuItem(title: "🖐 中键平移", action: #selector(togglePan), keyEquivalent: "m")
        panToggleMenuItem.target = self
        panToggleMenuItem.state = .on  // will be updated after panController is created
        menu.addItem(panToggleMenuItem)

        // Sensitivity submenu
        let sensMenu = NSMenu()
        for (index, option) in sensitivityOptions.enumerated() {
            let item = NSMenuItem(title: option.0, action: #selector(selectSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            sensMenu.addItem(item)
        }
        let sensMenuItem = NSMenuItem(title: "✋ 平移灵敏度", action: nil, keyEquivalent: "")
        sensMenuItem.submenu = sensMenu
        menu.addItem(sensMenuItem)

        // Launch at login
        launchAtLoginMenuItem = NSMenuItem(title: "🚀 开机启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "l")
        launchAtLoginMenuItem.target = self
        updateLaunchAtLoginStatus()
        menu.addItem(launchAtLoginMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: HID Monitor

    private func setupHIDMonitor() {
        scrollSuppressor = ScrollSuppressor(monitor: hidMonitor)
        loadSavedReverseScroll()
        reverseScrollMenuItem.state = scrollSuppressor.reverseVerticalScroll ? .on : .off

        hidMonitor.onDeviceConnected = { [weak self] in
            DispatchQueue.main.async {
                self?.deviceMenuItem.title = "M558: ✅ 已连接"
                self?.updateStatusDisplay()
            }
        }

        hidMonitor.onDeviceDisconnected = { [weak self] in
            DispatchQueue.main.async {
                self?.deviceMenuItem.title = "M558: ❌ 未连接"
                self?.updateStatusDisplay()
            }
        }

        hidMonitor.onTilt = { [weak self] direction in
            guard let self = self, self.isEnabled else { return }
            self.switchCount += 1
            self.desktopSwitcher.switchDesktop(direction: direction)
            DispatchQueue.main.async {
                self.updateStatusDisplay()
            }
        }

        hidMonitor.start()
    }

    // MARK: Pan Controller

    private func setupPanController() {
        panController = MiddlePanController(monitor: hidMonitor)
        loadSavedPanSettings()
        panToggleMenuItem.state = panController.enabled ? .on : .off
        // Update sensitivity submenu checkmarks.
        if let sensSubmenu = panToggleMenuItem.menu?.items.first(where: { $0.title == "✋ 平移灵敏度" })?.submenu {
            for item in sensSubmenu.items {
                let opt = sensitivityOptions[item.tag]
                item.state = (abs(panController.sensitivity - opt.1) < 0.01) ? .on : .off
            }
        }

        // The pan tap subscribes to mouse-button/move events, which on modern
        // macOS requires the "Input Monitoring" privacy permission (separate
        // from "Accessibility"). Proactively request it; the system will show
        // its own permission prompt if not yet decided.
        let access = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        NSLog("[M558] IOHIDRequestAccess(ListenEvent) = \(access)")

        if !panController.start() {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "中键平移需要「输入监控」权限"
                alert.informativeText = "请在  系统设置 → 隐私与安全性 → 输入监控  中允许 \(kAppName)\n\n授权后请完全退出并重新启动本应用。"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "打开系统设置")
                alert.addButton(withTitle: "稍后")
                let resp = alert.runModal()
                if resp == .alertFirstButtonReturn {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    // MARK: Scroll Suppressor

    private func setupScrollSuppressor() {
        if !scrollSuppressor.start() {
            // Show alert if event tap creation failed
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "辅助功能权限不足"
                alert.informativeText = "请在 系统设置 → 隐私与安全性 → 辅助功能 中允许 \(kAppName)"
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    // MARK: Accessibility

    private func checkAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            statusMenuItem.title = "状态: ⚠️ 需要辅助功能权限"
        }
    }

    // MARK: Actions

    @objc private func toggleEnabled() {
        isEnabled.toggle()
        updateStatusDisplay()
    }

    @objc private func selectDelay(_ sender: NSMenuItem) {
        let selected = delayOptions[sender.tag]
        kCooldownInterval = selected.1
        UserDefaults.standard.set(selected.1, forKey: "cooldownInterval")

        // Update checkmarks
        if let delayMenu = sender.menu {
            for item in delayMenu.items {
                item.state = (item.tag == sender.tag) ? .on : .off
            }
        }
    }

    @objc private func toggleReverseScroll() {
        scrollSuppressor.reverseVerticalScroll.toggle()
        UserDefaults.standard.set(scrollSuppressor.reverseVerticalScroll, forKey: "reverseVerticalScroll")
        reverseScrollMenuItem.state = scrollSuppressor.reverseVerticalScroll ? .on : .off
    }

    @objc private func toggleReverseDesktop() {
        desktopSwitcher.reverseDirection.toggle()
        UserDefaults.standard.set(desktopSwitcher.reverseDirection, forKey: "reverseDesktopDirection")
        reverseDesktopMenuItem.state = desktopSwitcher.reverseDirection ? .on : .off
    }

    @objc private func togglePan() {
        panController.enabled.toggle()
        UserDefaults.standard.set(panController.enabled, forKey: "panEnabled")
        panToggleMenuItem.state = panController.enabled ? .on : .off
    }

    @objc private func selectSensitivity(_ sender: NSMenuItem) {
        let selected = sensitivityOptions[sender.tag]
        panController.sensitivity = selected.1
        UserDefaults.standard.set(selected.1, forKey: "panSensitivity")
        if let submenu = sender.menu {
            for item in submenu.items {
                item.state = (item.tag == sender.tag) ? .on : .off
            }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "设置开机启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        updateLaunchAtLoginStatus()
    }

    private func updateLaunchAtLoginStatus() {
        let isEnabled = SMAppService.mainApp.status == .enabled
        launchAtLoginMenuItem.state = isEnabled ? .on : .off
    }

    @objc private func quit() {
        hidMonitor.stop()
        scrollSuppressor.stop()
        panController?.stop()
        NSApp.terminate(nil)
    }

    // MARK: UI Updates

    private func updateStatusDisplay() {
        if isEnabled {
            toggleMenuItem.title = "⏸ 暂停"
            if hidMonitor.isDeviceConnected {
                statusMenuItem.title = "状态: ✅ 运行中 (已切换 \(switchCount) 次)"
                statusItem.button?.title = "🖱️"
            } else {
                statusMenuItem.title = "状态: ⏳ 等待 M558 连接..."
                statusItem.button?.title = "🖱️"
            }
        } else {
            toggleMenuItem.title = "▶️ 恢复"
            statusMenuItem.title = "状态: ⏸ 已暂停"
            statusItem.button?.title = "🖱️"
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Main
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // No Dock icon
app.run()
