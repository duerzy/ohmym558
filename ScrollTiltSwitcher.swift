import Cocoa
import CoreGraphics

// MARK: - Configuration

/// Minimum horizontal scroll delta to trigger a desktop switch.
/// Increase this value if accidental triggers occur.
let kTiltThreshold: Int64 = 1

/// Cooldown interval (seconds) between desktop switches to prevent rapid firing.
let kCooldownInterval: TimeInterval = 0.5

/// Last switch timestamp for cooldown
var lastSwitchTime: Date = .distantPast

// MARK: - Desktop Switching

/// Simulate Control + Arrow key to switch desktop spaces via AppleScript
func switchDesktop(direction: String) {
    let now = Date()
    guard now.timeIntervalSince(lastSwitchTime) >= kCooldownInterval else {
        return
    }
    lastSwitchTime = now

    let keyCode: Int
    switch direction {
    case "left":
        keyCode = 123  // Left Arrow
    case "right":
        keyCode = 124  // Right Arrow
    default:
        return
    }

    // Use AppleScript via System Events — this triggers Mission Control reliably
    let script = """
    tell application "System Events"
        key code \(keyCode) using control down
    end tell
    """

    var error: NSDictionary?
    if let appleScript = NSAppleScript(source: script) {
        appleScript.executeAndReturnError(&error)
        if let error = error {
            print("⚠️  AppleScript error: \(error)")
        }
    }

    let arrow = direction == "left" ? "⬅️" : "➡️"
    print("\(arrow)  Switch desktop \(direction)")
}

// MARK: - Event Tap Callback

/// CGEventTap callback that intercepts scroll wheel events
func scrollEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {

    // If the tap gets disabled (e.g. by the system due to timeout), re-enable it
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let refcon = refcon {
            let tap = Unmanaged<CFMachPort>.fromOpaque(refcon).takeUnretainedValue()
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passRetained(event)
    }

    guard type == .scrollWheel else {
        return Unmanaged.passRetained(event)
    }

    // Get horizontal scroll delta (Axis 2 = horizontal / tilt)
    let deltaH = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)

    if deltaH != 0 {
        // Horizontal tilt detected — switch desktop
        if deltaH > 0 {
            switchDesktop(direction: "left")
        } else {
            switchDesktop(direction: "right")
        }
        // Consume the event (don't pass it through as horizontal scroll)
        return nil
    }

    // Vertical scroll: pass through normally
    return Unmanaged.passRetained(event)
}

// MARK: - Main

func main() {
    print("🖱️  ScrollTiltSwitcher — M558 Scroll Tilt → Desktop Switch")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("  Tilt threshold:  \(kTiltThreshold)")
    print("  Cooldown:        \(kCooldownInterval)s")
    print("  Scroll left  →   Switch to left desktop  (Control + ←)")
    print("  Scroll right →   Switch to right desktop  (Control + →)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // Check accessibility permission
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
    if !AXIsProcessTrustedWithOptions(options) {
        print("⚠️  Accessibility permission required!")
        print("   Go to: System Settings → Privacy & Security → Accessibility")
        print("   Add this application, then restart it.")
        print("   Waiting for permission...")

        // Wait and re-check
        while !AXIsProcessTrusted() {
            Thread.sleep(forTimeInterval: 1.0)
        }
        print("✅  Permission granted!")
    }

    // Create event tap to intercept scroll wheel events
    let eventMask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)

    guard let eventTap = CGEvent.tapCreate(
        tap: .cghidEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: eventMask,
        callback: scrollEventCallback,
        userInfo: nil
    ) else {
        print("❌  Failed to create event tap. Make sure Accessibility permission is granted.")
        exit(1)
    }

    // Pass the tap reference to the callback for re-enabling on timeout
    let tapPointer = Unmanaged.passUnretained(eventTap).toOpaque()

    // Re-create with userInfo
    guard let eventTapWithRef = CGEvent.tapCreate(
        tap: .cghidEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: eventMask,
        callback: scrollEventCallback,
        userInfo: tapPointer
    ) else {
        print("❌  Failed to create event tap.")
        exit(1)
    }

    // Invalidate the first tap since we're using the second one
    CFMachPortInvalidate(eventTap)

    let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTapWithRef, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
    CGEvent.tapEnable(tap: eventTapWithRef, enable: true)

    print("\n✅  Running! Tilt your scroll wheel to switch desktops.")
    print("   Press Control+C to stop.\n")

    CFRunLoopRun()
}

main()
