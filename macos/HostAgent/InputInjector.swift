import Foundation
import CoreGraphics
import IOKit.pwr_mgt
import NyaMacCore

/// Injects remote mouse (move, drag, relative FPS delta, buttons 1–5, smooth pixel wheel),
/// keyboard (PC/AT scancode -> macOS keycode with live modifier flags & optional Ctrl/Cmd swap),
/// Unicode text, and safe disconnect key/button release into the active macOS GUI session.
final class InputInjector {
    /// Magic user-data tag recognized by `VirtualDisplayAndPrivacy`'s `CGEventTap`
    /// so synthetic remote input passes through even when physical host input is blocked.
    static let syntheticEventTag: Int64 = 0x4E5941

    private let lock = NSLock()
    private var wakeAssertion: IOPMAssertionID = 0
    private var pressedButtons: Set<UInt32> = []
    private var pressedMacKeys: Set<UInt16> = []
    private var modifierFlags: CGEventFlags = []
    private var lastCursorPt: CGPoint = CGPoint(x: 200, y: 200)
    private var clickCount: Int64 = 1
    private var lastClickTime: CFAbsoluteTime = 0
    private var lastClickButton: UInt32 = 0
    private var lastClickPt: CGPoint = .zero

    var swapCmdCtrl: Bool = false

    private let eventSource = CGEventSource(stateID: .hidSystemState)

    /// Wake the display if it is asleep (important for unattended remote access).
    func wakeDisplay() {
        IOPMAssertionDeclareUserActivity(
            "NyaRemoteControl remote input" as CFString,
            kIOPMUserActiveLocal,
            &wakeAssertion
        )
    }

    func moveMouseAbs(normX: UInt32, normY: UInt32, displayBounds: CGRect) {
        let clampedX = min(65535, normX)
        let clampedY = min(65535, normY)
        let x = displayBounds.origin.x + (CGFloat(clampedX) / 65535.0) * max(1, displayBounds.width - 1)
        let y = displayBounds.origin.y + (CGFloat(clampedY) / 65535.0) * max(1, displayBounds.height - 1)
        let pt = CGPoint(x: x, y: y)

        lock.lock()
        let prev = lastCursorPt
        lastCursorPt = pt
        let (moveType, btn) = currentMoveEventTypeLocked()
        let flags = modifierFlags
        lock.unlock()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: moveType, mouseCursorPosition: pt, mouseButton: btn) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64((pt.x - prev.x).rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64((pt.y - prev.y).rounded()))
            ev.flags = flags
            postTagged(ev)
        }
    }

    func moveMouseRel(dx: Int32, dy: Int32, clampBounds: CGRect) {
        lock.lock()
        var pt = CGPoint(x: lastCursorPt.x + CGFloat(dx), y: lastCursorPt.y + CGFloat(dy))
        if clampBounds.width > 1 && clampBounds.height > 1 {
            pt.x = min(max(pt.x, clampBounds.minX), clampBounds.maxX - 1)
            pt.y = min(max(pt.y, clampBounds.minY), clampBounds.maxY - 1)
        }
        lastCursorPt = pt
        let (moveType, btn) = currentMoveEventTypeLocked()
        let flags = modifierFlags
        lock.unlock()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: moveType, mouseCursorPosition: pt, mouseButton: btn) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
            ev.flags = flags
            postTagged(ev)
        }
    }

    func mouseButton(_ button: UInt32, down: Bool) {
        lock.lock()
        let pt = lastCursorPt
        if down {
            pressedButtons.insert(button)
        } else {
            pressedButtons.remove(button)
        }
        let now = CFAbsoluteTimeGetCurrent()
        if down {
            let dist = hypot(pt.x - lastClickPt.x, pt.y - lastClickPt.y)
            if button == lastClickButton && (now - lastClickTime) < 0.45 && dist < 6.0 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            lastClickTime = now
            lastClickButton = button
            lastClickPt = pt
        }
        let clicks = clickCount
        let flags = modifierFlags
        lock.unlock()

        let (type, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case 2:
                return (down ? .rightMouseDown : .rightMouseUp, .right)
            case 3:
                return (down ? .otherMouseDown : .otherMouseUp, .center)
            case 4:
                return (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: 3) ?? .center)
            case 5:
                return (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: 4) ?? .center)
            default:
                return (down ? .leftMouseDown : .leftMouseUp, .left)
            }
        }()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.setIntegerValueField(.mouseEventClickState, value: clicks)
            if button >= 3 {
                ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(cgBtn.rawValue))
            }
            ev.flags = flags
            postTagged(ev)
        }
    }

    func scroll(dx: Int32, dy: Int32) {
        lock.lock()
        let flags = modifierFlags
        lock.unlock()
        // Protocol wheel units are 1/120 of a notch (WHEEL_DELTA). Scale smoothly to macOS pixel units.
        let pxY = Int32((Double(dy) / 120.0 * 32.0).rounded())
        let pxX = Int32((Double(dx) / 120.0 * 32.0).rounded())
        if pxY == 0 && pxX == 0 && (dx != 0 || dy != 0) {
            let fallbackY: Int32 = dy > 0 ? 1 : (dy < 0 ? -1 : 0)
            let fallbackX: Int32 = dx > 0 ? 1 : (dx < 0 ? -1 : 0)
            if let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2, wheel1: fallbackY, wheel2: fallbackX, wheel3: 0) {
                ev.flags = flags
                postTagged(ev)
            }
            return
        }
        if let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2, wheel1: pxY, wheel2: pxX, wheel3: 0) {
            ev.flags = flags
            postTagged(ev)
        }
    }

    func key(scancode: UInt32, extended: Bool, down: Bool) {
        guard let macKey = KeyMap.scancodeToMac(Scancode(scancode, extended: extended), swapCmdCtrl: swapCmdCtrl) else {
            return
        }
        lock.lock()
        if down {
            pressedMacKeys.insert(macKey)
        } else {
            pressedMacKeys.remove(macKey)
        }
        updateModifierFlagsLocked(macKey: macKey, down: down)
        let flags = modifierFlags
        lock.unlock()

        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: macKey, keyDown: down) {
            ev.flags = flags
            postTagged(ev)
        }
    }

    func typeUnicode(_ text: String) {
        guard !text.isEmpty else { return }
        if text == " " {
            tapVirtualKey(0x31) // Space (preserves space-based shortcuts for legacy/IME-only senders)
            return
        }
        var chunk: [UniChar] = []
        let flushChunk = {
            guard !chunk.isEmpty else { return }
            if let down = CGEvent(keyboardEventSource: self.eventSource, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: self.eventSource, virtualKey: 0, keyDown: false) {
                chunk.withUnsafeBufferPointer { buf in
                    down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                self.postTagged(down)
                self.postTagged(up)
            }
            chunk.removeAll(keepingCapacity: true)
        }

        for ch in text {
            if ch == "\n" || ch == "\r" {
                flushChunk()
                tapVirtualKey(0x24) // Return
            } else if ch == "\t" {
                flushChunk()
                tapVirtualKey(0x30) // Tab
            } else {
                chunk.append(contentsOf: String(ch).utf16)
                if chunk.count >= 16 {
                    flushChunk()
                }
            }
        }
        flushChunk()
    }

    /// Release all currently held keys and mouse buttons (called on `ReleaseAll` or client disconnect).
    func releaseAll() {
        lock.lock()
        let heldKeys = Array(pressedMacKeys)
        let heldBtns = Array(pressedButtons)
        pressedMacKeys.removeAll()
        pressedButtons.removeAll()
        modifierFlags = []
        lock.unlock()

        for btn in heldBtns {
            mouseButton(btn, down: false)
        }
        for key in heldKeys {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: key, keyDown: false) {
                ev.flags = []
                postTagged(ev)
            }
        }
    }

    // MARK: - Helpers

    private func tapVirtualKey(_ keyCode: CGKeyCode) {
        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            postTagged(down)
            postTagged(up)
        }
    }

    private func currentMoveEventTypeLocked() -> (CGEventType, CGMouseButton) {
        if pressedButtons.contains(1) {
            return (.leftMouseDragged, .left)
        }
        if pressedButtons.contains(2) {
            return (.rightMouseDragged, .right)
        }
        if pressedButtons.contains(3) {
            return (.otherMouseDragged, .center)
        }
        return (.mouseMoved, .left)
    }

    private func updateModifierFlagsLocked(macKey: UInt16, down: Bool) {
        let flag: CGEventFlags? = {
            switch macKey {
            case 0x37, 0x36: return .maskCommand
            case 0x38, 0x3C: return .maskShift
            case 0x3B, 0x3E: return .maskControl
            case 0x3A, 0x3D: return .maskAlternate
            default: return nil
            }
        }()
        guard let f = flag else { return }
        if down {
            modifierFlags.insert(f)
        } else {
            // Only clear if the sibling left/right modifier isn't still held.
            let stillHeld: Bool = {
                switch f {
                case .maskCommand: return pressedMacKeys.contains(0x37) || pressedMacKeys.contains(0x36)
                case .maskShift: return pressedMacKeys.contains(0x38) || pressedMacKeys.contains(0x3C)
                case .maskControl: return pressedMacKeys.contains(0x3B) || pressedMacKeys.contains(0x3E)
                case .maskAlternate: return pressedMacKeys.contains(0x3A) || pressedMacKeys.contains(0x3D)
                default: return false
                }
            }()
            if !stillHeld {
                modifierFlags.remove(f)
            }
        }
    }

    private func postTagged(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }
}
