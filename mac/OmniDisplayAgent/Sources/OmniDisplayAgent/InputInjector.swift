// Normalized (x,y) ∈ [0,1]² (top-left origin) → target display global coordinates
// Mouse, keyboard (HID code passthrough) and Pencil events only.

import Foundation
import CoreGraphics
import ApplicationServices

final class InputInjector {

    private(set) var displayID: CGDirectDisplayID = kCGNullDirectDisplay
    /// Stream crop region (VD pixel coordinates; nil = full-screen mapping) — with a cropped stream, touch coordinates map into the crop region.
    private var region: CGRect?
    private var lastGlobal: CGPoint?
    private var buttonDown = false
    private var rightButtonDown = false
    private var pressedKeys = Set<CGKeyCode>()

    func reset() {
        releasePressedInputs()
        setTarget(displayID: kCGNullDirectDisplay)
    }

    /// The transport may change without tearing down the display or capture.
    func releasePressedInputs() {
        let position = lastGlobal ?? .zero
        if buttonDown { postMouse(.leftMouseUp, position, button: .left) }
        if rightButtonDown { postMouse(.rightMouseUp, position, button: .right) }
        if pencilActive {
            postTabletMouse(.leftMouseUp, position, pressure: 0, tiltX: 0, tiltY: 0)
            ensureProximity(enter: false)
        }
        for key in pressedKeys { postKey(key, flags: [], down: false) }
        pressedKeys.removeAll()
        buttonDown = false
        rightButtonDown = false
        pencilActive = false
        lastGlobal = nil
    }
    private var warnedNoTarget = false

    private let sharedSource = CGEventSource(stateID: .combinedSessionState)

    private var pencilActive = false
    private let kTabletDeviceID: Int64 = 0x1A2B_3C4D
    private let F_TAB_PRESSURE = CGEventField(rawValue: 19)!   // kCGTabletEventPointPressure
    private let F_TAB_TILTX = CGEventField(rawValue: 20)!      // kCGTabletEventTiltX
    private let F_TAB_TILTY = CGEventField(rawValue: 21)!      // kCGTabletEventTiltY
    private let F_TAB_DEVICEID = CGEventField(rawValue: 24)!   // kCGTabletEventDeviceID
    private let F_MOUSE_SUBTYPE = CGEventField(rawValue: 7)!   // kCGMouseEventSubtype
    private let F_MOUSE_PRESSURE = CGEventField(rawValue: 2)!  // kCGMouseEventPressure
    private let F_PROX_VENDOR = CGEventField(rawValue: 28)!    // Wacom VID
    private let F_PROX_TABLETID = CGEventField(rawValue: 29)!
    private let F_PROX_POINTERID = CGEventField(rawValue: 30)!
    private let F_PROX_DEVICEID = CGEventField(rawValue: 31)!
    private let F_PROX_SYSTABLETID = CGEventField(rawValue: 32)!
    private let F_PROX_VENDORPTRTYPE = CGEventField(rawValue: 33)!
    private let F_PROX_PTRSERIAL = CGEventField(rawValue: 34)!
    private let F_PROX_UNIQUEID = CGEventField(rawValue: 35)!
    private let F_PROX_CAPMASK = CGEventField(rawValue: 36)!
    private let F_PROX_PTRTYPE = CGEventField(rawValue: 37)!
    private let F_PROX_ENTER = CGEventField(rawValue: 38)!

    func setTarget(displayID: CGDirectDisplayID, region: CGRect? = nil) {
        self.displayID = displayID
        self.region = region
        AgentLog.shared.info("input", "target display = \(displayID)\(region != nil ? " region=\(region!)" : "")")
    }

    // CGRect's upper edges are exclusive. A touch at 1.0 must land on
    // the final pixel of this display, including when its origin is negative.
    static func position(x: Double, y: Double, in bounds: CGRect) -> CGPoint? {
        guard (0...1).contains(x), (0...1).contains(y),
              bounds.width >= 1, bounds.height >= 1 else { return nil }
        return CGPoint(x: min(bounds.maxX - 1, bounds.minX + x * bounds.width),
                       y: min(bounds.maxY - 1, bounds.minY + y * bounds.height))
    }

    private func toGlobal(_ x: Double?, _ y: Double?) -> CGPoint? {
        guard let x, let y else { return nil }
        let bounds = CGDisplayBounds(displayID)
        let target = region.map { $0.offsetBy(dx: bounds.minX, dy: bounds.minY).intersection(bounds) } ?? bounds
        return Self.position(x: x, y: y, in: target)
    }

    /// Entry point for control-channel input messages.
    func handle(kind: String, x: Double?, y: Double?, dx: Double?, dy: Double?,
                press: Bool?, code: Int?, flags: Int?, down: Bool?,
                pressure: Double?, tiltX: Double?, tiltY: Double?) {
        guard displayID != kCGNullDirectDisplay else {
            if !warnedNoTarget {
                warnedNoTarget = true
                AgentLog.shared.warn("input", "input received but no target display set (streaming not started?)")
            }
            return
        }
        switch kind {
        case "move":
            guard let g = toGlobal(x, y) else { return }
            // Press-and-drag must send leftMouseDragged (mouseMoved can't drag windows).
            postMouse(buttonDown ? .leftMouseDragged : .mouseMoved, g,
                      button: buttonDown ? .left : .center)
            lastGlobal = g
        case "rdown":
            guard !rightButtonDown, let g = toGlobal(x, y) else { return }
            rightButtonDown = true
            lastGlobal = g
            postMouse(.rightMouseDown, g, button: .right)
        case "rup":
            guard rightButtonDown, let g = toGlobal(x, y) ?? lastGlobal else { return }
            rightButtonDown = false
            postMouse(.rightMouseUp, g, button: .right)
            lastGlobal = g
        case "down":
            guard !buttonDown, let g = toGlobal(x, y) else { return }
            buttonDown = true
            postMouse(.leftMouseDown, g, button: .left)
            lastGlobal = g
        case "up":
            guard buttonDown, let g = toGlobal(x, y) ?? lastGlobal else { return }
            buttonDown = false
            postMouse(.leftMouseUp, g, button: .left)
        case "scroll":
            let dx = dx ?? 0, dy = dy ?? 0
            guard abs(dx) <= 32767, abs(dy) <= 32767 else { return }
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                wheelCount: 2,
                                wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) {
                post(ev)
            }
        case "key":
            guard let hid = code else { return }
            if let vk = Self.hidToVK(hid) {
                let fl = flags.map { CGEventFlags(rawValue: UInt64(bitPattern: Int64($0))) } ?? []
                if down ?? true { pressedKeys.insert(vk) } else { pressedKeys.remove(vk) }
                postKey(vk, flags: fl, down: down ?? true)
            } else {
                AgentLog.shared.warn("input", "unmapped HID key \(hid)")
            }
        case "p_down":
            guard !pencilActive, let g = toGlobal(x, y) else { return }
            lastGlobal = g
            ensureProximity(enter: true)
            postTabletMouse(.leftMouseDown, g, pressure: pressure ?? 0.1, tiltX: tiltX ?? 0, tiltY: tiltY ?? 0)
            pencilActive = true
        case "p_move":
            guard pencilActive, let g = toGlobal(x, y) else { return }
            lastGlobal = g
            ensureProximity(enter: true)
            postTabletMouse(.leftMouseDragged, g, pressure: pressure ?? 0.3, tiltX: tiltX ?? 0, tiltY: tiltY ?? 0)
            pencilActive = true
        case "p_up":
            guard pencilActive, let g = toGlobal(x, y) ?? lastGlobal else { return }
            lastGlobal = g
            postTabletMouse(.leftMouseUp, g, pressure: 0, tiltX: tiltX ?? 0, tiltY: tiltY ?? 0)
            pencilActive = false
            ensureProximity(enter: false)
        default:
            break
        }
    }

    private func ensureProximity(enter: Bool) {
        guard let ev = CGEvent(source: sharedSource) else { return }
        ev.type = .tabletProximity
        ev.setIntegerValueField(F_PROX_VENDOR, value: 0x056A)          // Wacom VID
        ev.setIntegerValueField(F_PROX_TABLETID, value: 0x0001_0001)
        ev.setIntegerValueField(F_PROX_POINTERID, value: 0x0002_0002)
        ev.setIntegerValueField(F_PROX_DEVICEID, value: kTabletDeviceID)
        ev.setIntegerValueField(F_PROX_SYSTABLETID, value: 0x0000_0100)
        ev.setIntegerValueField(F_PROX_VENDORPTRTYPE, value: 0x0802)  // Grip Pen
        ev.setIntegerValueField(F_PROX_PTRSERIAL, value: 0x0BAD_BEEF)
        ev.setIntegerValueField(F_PROX_UNIQUEID, value: 0x1234_5678)
        ev.setIntegerValueField(F_PROX_CAPMASK, value: 0x05C7)        // pressure+tilt+rotation+buttons
        ev.setIntegerValueField(F_PROX_PTRTYPE, value: 1)
        ev.setIntegerValueField(F_PROX_ENTER, value: enter ? 1 : 0)
        post(ev)
    }

    private func postTabletMouse(_ type: CGEventType, _ position: CGPoint,
                                 pressure: Double, tiltX: Double, tiltY: Double) {
        guard let ev = CGEvent(mouseEventSource: sharedSource, mouseType: type,
                               mouseCursorPosition: position, mouseButton: .left) else { return }
        ev.setIntegerValueField(F_MOUSE_SUBTYPE, value: 1)                 // tablet-point
        ev.setIntegerValueField(F_TAB_DEVICEID, value: kTabletDeviceID)
        let force = pressure.isFinite ? min(1, max(0, pressure)) : 0
        ev.setDoubleValueField(F_TAB_PRESSURE, value: force)
        ev.setDoubleValueField(F_MOUSE_PRESSURE, value: force)
        ev.setDoubleValueField(F_TAB_TILTX, value: tiltX.isFinite ? min(1, max(-1, tiltX)) : 0)
        ev.setDoubleValueField(F_TAB_TILTY, value: tiltY.isFinite ? min(1, max(-1, tiltY)) : 0)
        post(ev)
    }

    private func post(_ event: CGEvent) {
        #if INTEGRATION_TEST
        Metrics.shared.bump("test_input")
        #else
        event.post(tap: .cghidEventTap)
        #endif
    }

    private func postMouse(_ type: CGEventType, _ position: CGPoint, button: CGMouseButton) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type,
                               mouseCursorPosition: position, mouseButton: button) else { return }
        post(ev)
    }

    private func postKey(_ vk: CGKeyCode, flags: CGEventFlags, down: Bool) {
        guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: down) else { return }
        ev.flags = flags
        post(ev)
    }

    // MARK: - HID(USB Usage) → Mac virtualKey(kVK) mapping
    // HID letter zone 4-29 follows alphabet order A..Z; punctuation/function/modifier per HUT 1.12
    static func hidToVK(_ hid: Int) -> CGKeyCode? {
        let letters: [Int: CGKeyCode] = [ // HID A..Z → kVK_ANSI_X
            4: 0, 5: 11, 6: 8, 7: 2, 8: 14, 9: 3, 10: 5, 11: 4, 12: 34, 13: 38,
            14: 40, 15: 37, 16: 46, 17: 45, 18: 31, 19: 35, 20: 12, 21: 15, 22: 1, 23: 17,
            24: 32, 25: 9, 26: 13, 27: 7, 28: 16, 29: 6,
        ]
        let digits: [Int: CGKeyCode] = [ // 1..0 → kVK
            30: 18, 31: 19, 32: 20, 33: 21, 34: 23, 35: 22, 36: 26, 37: 28, 38: 25, 39: 29,
        ]
        let map: [Int: CGKeyCode] = [
            40: 36,  // Return
            41: 53,  // Escape
            42: 51,  // Backspace
            43: 48,  // Tab
            44: 49,  // Space
            45: 27,  // -
            46: 24,  // =
            47: 33,  // [
            48: 30,  // ]
            49: 42,  // backslash
            50: 50,  // Non-US #~
            51: 41,  // ;
            52: 39,  // '
            53: 50,  // `
            54: 43,  // ,
            55: 47,  // .
            56: 46,  // /
            57: 57,  // CapsLock
            58: 122, 59: 120, 60: 99, 61: 118, 62: 96, 63: 97, 64: 98, 65: 100, 66: 101, 67: 109, 68: 103, 69: 111, // F1-F12
            73: 114, // Insert→Help
            74: 115, // Home
            75: 116, // PageUp
            76: 117, // Delete(Forward)
            77: 119, // End
            78: 121, // PageDown
            79: 124, // Right
            80: 123, // Left
            81: 125, // Down
            82: 126, // Up
            224: 59, 225: 56, 226: 58, 227: 55, // L-Ctrl/Shift/Alt/Cmd
            228: 59, 229: 56, 230: 58, 231: 55, // R-Ctrl/Shift/Alt/Cmd
        ]
        return letters[hid] ?? digits[hid] ?? map[hid]
    }
}
