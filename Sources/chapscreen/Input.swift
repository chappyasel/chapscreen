import AppKit
import ApplicationServices
import CoreGraphics

/// Turns touch and keyboard messages from the phone into mouse and key events on this Mac.
/// Positions arrive normalized (0...1) relative to the streamed display or window.
final class Input {
    /// The target's current frame in global points (top-left origin) and, for a window, its owner.
    func frame(of target: Target) -> (rect: CGRect, pid: pid_t?)? {
        switch target {
        case .display(let id):
            return (CGDisplayBounds(id), nil)
        case .window(let id):
            guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
                  let w = info.first,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return (rect, (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value)
        }
    }

    func handle(_ msg: [String: Any], target: Target) {
        guard let type = msg["t"] as? String, let (rect, pid) = frame(of: target) else { return }
        let x = msg["x"] as? Double ?? 0.5, y = msg["y"] as? Double ?? 0.5
        let point = CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)

        // Raise a covered window before input that lands on it, but not on every drag or hover step.
        if case .window(let id) = target, let pid, !["move", "up", "hover"].contains(type) {
            bringToFront(window: id, rect: rect, pid: pid)
        }
        let flags = Self.flags(msg["mods"] as? [String] ?? [])

        switch type {
        case "tap":
            click(at: point, right: msg["right"] as? Bool ?? false, count: msg["n"] as? Int ?? 1, flags: flags)
        case "down":
            mouse(.leftMouseDown, at: point, flags: flags)
        case "move":
            mouse(.leftMouseDragged, at: point, flags: flags)
        case "up":
            mouse(.leftMouseUp, at: point, flags: flags)
        case "hover":
            mouse(.mouseMoved, at: point, flags: flags)
        case "scroll":
            let dx = (msg["dx"] as? Double ?? 0) * rect.width
            let dy = (msg["dy"] as? Double ?? 0) * rect.height
            scroll(at: point, dx: Int32(dx.rounded()), dy: Int32(dy.rounded()))
        case "text":
            if let s = msg["s"] as? String { typeText(s) }
        case "key":
            if let k = msg["k"] as? String { press(k, flags: flags) }
        default:
            break
        }
    }

    // MARK: Phone-sized windows

    /// Windows resized to the phone's shape, with the frame to restore.
    private var originalFrames: [CGWindowID: CGRect] = [:]

    func isFitted(_ target: Target) -> Bool {
        if case .window(let id) = target { return originalFrames[id] != nil }
        return false
    }

    /// Resizes a window to the phone's shape (height / width = `aspect`) at a width where its text
    /// stays readable on the phone, or puts it back. Returns whether it's now phone-sized, or nil if
    /// the target isn't a window that can be resized.
    func toggleFit(_ target: Target, aspect: Double) -> Bool? {
        guard case .window(let id) = target, let (rect, pid) = frame(of: target), let pid,
              let window = axWindow(matching: rect, pid: pid) else { return nil }
        if let original = originalFrames.removeValue(forKey: id) {
            setFrame(window, original)
            return false
        }
        setFrame(window, phoneFrame(for: rect, aspect: aspect))
        originalFrames[id] = rect
        return true
    }

    /// Reshapes a window that's already phone-sized, after the space on the phone changed (the
    /// keyboard opened or closed). The frame to restore stays the one from before the first fit.
    func refit(_ target: Target, aspect: Double) {
        guard case .window(let id) = target, originalFrames[id] != nil, let (rect, pid) = frame(of: target), let pid,
              let window = axWindow(matching: rect, pid: pid) else { return }
        setFrame(window, phoneFrame(for: rect, aspect: aspect))
    }

    /// Presses the window's close button, as a click on it would. A window with unsaved changes
    /// asks first, and stays open until that's answered.
    func close(_ target: Target) -> Bool {
        guard case .window(let id) = target, let (rect, pid) = frame(of: target), let pid,
              let window = axWindow(matching: rect, pid: pid) else { return false }
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success,
              let button else { return false }
        guard AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else { return false }
        originalFrames[id] = nil
        return true
    }

    private func phoneFrame(for rect: CGRect, aspect: Double) -> CGRect {
        // The display under the window's center, less the menu bar and a margin.
        var display = CGMainDisplayID()
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &display, &count)
        let bounds = CGDisplayBounds(display)
        let screen = CGRect(x: bounds.minX + 8, y: bounds.minY + 40, width: bounds.width - 16, height: bounds.height - 48)
        let aspect = min(3, max(0.3, aspect))
        // About 520 points wide shows at three quarters scale on a phone, which keeps 13-point text legible.
        var size = CGSize(width: 520, height: 520 * aspect)
        if size.height > screen.height { size = CGSize(width: screen.height / aspect, height: screen.height) }
        let origin = CGPoint(x: min(max(rect.minX, screen.minX), screen.maxX - size.width),
                             y: min(max(rect.minY, screen.minY), screen.maxY - size.height))
        return CGRect(origin: origin, size: size)
    }

    private func setFrame(_ window: AXUIElement, _ frame: CGRect) {
        var origin = frame.origin, size = frame.size
        // Move first, so a window near the screen's edge has room to grow.
        if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v) }
        if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, v) }
    }

    // MARK: Focus

    /// Clicks land on whatever window is on top, so raise the streamed window first if it's covered.
    private func bringToFront(window id: CGWindowID, rect: CGRect, pid: pid_t) {
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let topmost = onScreen.first { ($0[kCGWindowLayer as String] as? Int) == 0 }
        if (topmost?[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id { return }

        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        if let w = axWindow(matching: rect, pid: pid) {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            usleep(50_000)
        }
    }

    /// The Accessibility element for the app's window with this frame.
    private func axWindow(matching rect: CGRect, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for w in windows {
            var pos = CGPoint.zero, size = CGSize.zero
            var pv: CFTypeRef?, sv: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success, let pv {
                AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
            }
            if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success, let sv {
                AXValueGetValue(sv as! AXValue, .cgSize, &size)
            }
            if abs(pos.x - rect.minX) < 2, abs(pos.y - rect.minY) < 2,
               abs(size.width - rect.width) < 2, abs(size.height - rect.height) < 2 {
                return w
            }
        }
        return nil
    }

    // MARK: Mouse

    private func post(_ event: CGEvent?) { event?.post(tap: .cghidEventTap) }

    private func click(at p: CGPoint, right: Bool, count: Int, flags: CGEventFlags) {
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        for type in [down, up] {
            let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
            e?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            e?.flags = flags
            post(e)
            usleep(8_000)
        }
    }

    /// One step of a drag (down, dragged, up) or a plain cursor move.
    private func mouse(_ type: CGEventType, at p: CGPoint, flags: CGEventFlags) {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
        e?.flags = flags
        post(e)
    }

    private func scroll(at p: CGPoint, dx: Int32, dy: Int32) {
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
        e?.location = p
        post(e)
    }

    // MARK: Keyboard

    /// Characters typed with Shift on a US keyboard, mapped to their unshifted key.
    private static let shifted: [Character: String] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// Some apps (iTerm, for one) ignore key events that carry only a Unicode string, so send the
    /// real US-layout key code and Shift when the character has one, with the exact string attached.
    private func typeText(_ s: String) {
        for ch in s {
            var code: CGKeyCode = 0
            var flags: CGEventFlags = []
            if ch == " " {
                code = 49
            } else if ch == "\n" {
                code = 36
            } else if let base = Self.shifted[ch], let c = Self.keyCodes[base] {
                code = c; flags = .maskShift
            } else if let c = Self.keyCodes[String(ch).lowercased()], ch.isASCII {
                code = c
                if ch.isUppercase { flags = .maskShift }
            }
            let units = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                e?.flags = flags
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(e)
            }
        }
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "enter": 36, "tab": 48, "space": 49, "backspace": 51, "escape": 53, "delete": 117,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
        "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50,
    ]

    static func flags(_ mods: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for m in mods {
            switch m {
            case "cmd": flags.insert(.maskCommand)
            case "ctrl": flags.insert(.maskControl)
            case "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: break
            }
        }
        return flags
    }

    /// A named key or a single character, with modifiers. A shifted symbol such as "!" presses its
    /// key with Shift, so ⌘ plus "?" works like it does on a US keyboard.
    private func press(_ key: String, flags: CGEventFlags) {
        var flags = flags
        var code = Self.keyCodes[key.lowercased()]
        if code == nil, key.count == 1, let base = Self.shifted[key.first!] {
            code = Self.keyCodes[base]
            flags.insert(.maskShift)
        }
        guard let code else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            post(e)
        }
    }
}
