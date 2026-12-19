import ApplicationServices
import CoreGraphics
import Foundation

/// Tracks the focused text-input caret rectangle on macOS via the Accessibility
/// API (`AXFocusedUIElement` -> `AXSelectedTextRange` -> `AXBoundsForRange`) on a
/// background utility queue, and reports normalized `0..65535` coordinates per
/// active streaming slot so remote clients with local IME pass-through can place
/// their candidate window right at the active typing position.
final class CaretTracker {
    struct CaretSnapshot: Equatable {
        let visible: Bool
        let x: UInt32
        let y: UInt32
        let width: UInt32
        let height: UInt32
        let slot: UInt32
    }

    var onCaretState: ((Bool, UInt32, UInt32, UInt32, UInt32, UInt32) -> Void)?

    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.nyaremote.host.caret", qos: .utility)
    private var slots: [CursorCapturer.SlotGeometry] = []
    private let slotsLock = NSLock()
    private var lastPerSlot: [UInt32: CaretSnapshot] = [:]
    private var pokeWorkItem: DispatchWorkItem?

    func updateSlots(_ activeSlots: [CursorCapturer.SlotGeometry]) {
        slotsLock.lock()
        self.slots = activeSlots
        let empty = activeSlots.isEmpty
        slotsLock.unlock()

        if empty {
            stop()
        } else if timer == nil {
            start()
        }
    }

    func resetCache() {
        queue.async { [weak self] in
            self?.lastPerSlot.removeAll()
        }
    }

    /// Triggers an accelerated re-poll shortly after keyboard/mouse/text input
    /// so focus switches (Tab, Cmd+L, click) and typing update the caret promptly.
    func poke() {
        queue.async { [weak self] in
            guard let self, self.timer != nil else { return }
            self.pokeWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.pollOnce()
            }
            self.pokeWorkItem = item
            self.queue.asyncAfter(deadline: .now() + .milliseconds(35), execute: item)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.pokeWorkItem?.cancel()
            self?.pokeWorkItem = nil
            self?.timer?.cancel()
            self?.timer = nil
            self?.lastPerSlot.removeAll()
        }
    }

    private func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(120))
            t.setEventHandler { [weak self] in
                self?.pollOnce()
            }
            t.resume()
            self.timer = t
        }
    }

    private func pollOnce() {
        slotsLock.lock()
        let currentSlots = slots
        slotsLock.unlock()
        guard !currentSlots.isEmpty else { return }

        let activeRect: CGRect? = AXIsProcessTrusted() ? Self.queryFocusedCaretRect() : nil

        for g in currentSlots {
            let snap: CaretSnapshot
            if let r = activeRect,
               g.logicalBounds.width > 0,
               g.logicalBounds.height > 0,
               g.logicalBounds.contains(CGPoint(x: r.minX, y: r.midY)) {
                let nx = Self.norm((r.minX - g.logicalBounds.minX) / g.logicalBounds.width)
                let ny = Self.norm((r.minY - g.logicalBounds.minY) / g.logicalBounds.height)
                let nw = Self.norm(r.width / g.logicalBounds.width)
                let nh = Self.norm(r.height / g.logicalBounds.height)
                snap = CaretSnapshot(visible: true, x: nx, y: ny, width: nw, height: nh, slot: g.slot)
            } else {
                snap = CaretSnapshot(visible: false, x: 0, y: 0, width: 0, height: 0, slot: g.slot)
            }

            if lastPerSlot[g.slot] == snap {
                continue
            }
            lastPerSlot[g.slot] = snap
            onCaretState?(snap.visible, snap.x, snap.y, snap.width, snap.height, snap.slot)
        }
    }

    private static func norm(_ v: CGFloat) -> UInt32 {
        let clamped = max(0.0, min(1.0, Double(v)))
        return UInt32((clamped * 65535.0).rounded())
    }

    private static func queryFocusedCaretRect() -> CGRect? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.12)

        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard err == .success, let fRef = focusedRef, CFGetTypeID(fRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = unsafeBitCast(fRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.12)

        // 1. Primary path: AXSelectedTextRange -> AXBoundsForRange (exact caret rect).
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        ) == .success, let rRef = rangeRef, CFGetTypeID(rRef) == AXValueGetTypeID() {
            let axRange = unsafeBitCast(rRef, to: AXValue.self)
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axRange, .cfRange, &cfRange), cfRange.location >= 0, cfRange.length >= 0 {
                let caretEnd = cfRange.location + cfRange.length

                // Try zero-length range at the caret end first.
                if let r = boundsForRange(focused, CFRange(location: caretEnd, length: 0)),
                   isSaneCaretRect(r) {
                    return r
                }

                // Some Chromium/Electron/WebKit controls return an empty rect for 0-length
                // ranges; fall back to the preceding character and take its right edge.
                if caretEnd > 0,
                   let prev = boundsForRange(focused, CFRange(location: caretEnd - 1, length: 1)),
                   isSaneCaretRect(prev) {
                    return CGRect(x: prev.maxX, y: prev.minY, width: 2, height: prev.height)
                }

                // Try the raw selection range (e.g. when text is highlighted).
                if cfRange.length > 0,
                   let sel = boundsForRange(focused, cfRange),
                   isSaneCaretRect(sel) {
                    return CGRect(x: sel.maxX, y: sel.minY, width: 2, height: sel.height)
                }
            }
        }

        // 2. Fallback only for compact single-line text inputs (never full WebArea/TextArea).
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           (role == (kAXTextFieldRole as String)
            || role == (kAXComboBoxRole as String)
            || role == "AXSearchField") {
            if let frame = elementFrame(focused), frame.height >= 12, frame.height <= 72, frame.width >= 16 {
                let padY = max(2, (frame.height - min(frame.height, 22)) / 2)
                return CGRect(
                    x: frame.minX + 8,
                    y: frame.minY + padY,
                    width: 2,
                    height: min(frame.height - padY * 2, 24)
                )
            }
        }

        return nil
    }

    private static func boundsForRange(_ element: AXUIElement, _ range: CFRange) -> CGRect? {
        var r = range
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var outRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            param,
            &outRef
        )
        guard err == .success, let oRef = outRef, CFGetTypeID(oRef) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(oRef, to: AXValue.self)
        var rect = CGRect.zero
        guard AXValueGetValue(axVal, .cgRect, &rect) else { return nil }
        return rect
    }

    private static func elementFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pRef = posRef, CFGetTypeID(pRef) == AXValueGetTypeID(),
              let sRef = sizeRef, CFGetTypeID(sRef) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(pRef, to: AXValue.self), .cgPoint, &pt),
              AXValueGetValue(unsafeBitCast(sRef, to: AXValue.self), .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func isSaneCaretRect(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return false
        }
        if rect.origin == .zero && rect.size.width == 0 && rect.size.height == 0 {
            return false
        }
        return rect.size.height >= 4 && rect.size.height <= 240 && rect.size.width >= 0 && rect.size.width <= 1200
    }
}
