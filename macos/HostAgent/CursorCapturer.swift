import AppKit
import CoreGraphics
import Foundation

/// Captures live macOS cursor position and `NSCursor` RGBA pointer shapes (Arrow, I-Beam,
/// Pointing Hand, Resize, etc.) at 60 Hz while remote streaming is active, so clients
/// with `FEATURE_LOCAL_CURSOR` render crisp hardware pointers without video latency.
final class CursorCapturer {
    struct SlotGeometry {
        let slot: UInt32
        let displayId: CGDirectDisplayID
        let logicalBounds: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
    }

    var onCursorShape: ((UInt32, UInt16, UInt16, Int16, Int16, Data) -> Void)?
    var onCursorState: ((UInt32, Bool, Int32, Int32, UInt32) -> Void)?

    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.nyaremote.host.cursor", qos: .userInteractive)
    private var slots: [SlotGeometry] = []
    private let slotsLock = NSLock()
    private var sentShapes: Set<UInt32> = []
    private var lastStatePerSlot: [UInt32: (UInt32, Bool, Int32, Int32)] = [:]

    func updateSlots(_ activeSlots: [SlotGeometry]) {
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
            self?.sentShapes.removeAll()
            self?.lastStatePerSlot.removeAll()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(16))
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        self.timer = t
    }

    private func pollOnce() {
        slotsLock.lock()
        let currentSlots = slots
        slotsLock.unlock()
        guard !currentSlots.isEmpty else { return }

        guard let globalPt = CGEvent(source: nil)?.location else { return }
        let visible = true

        // Sample current system cursor shape on main thread safely (or fallback to NSCursor.arrow).
        var cursorObj: NSCursor?
        if Thread.isMainThread {
            cursorObj = NSCursor.currentSystem ?? NSCursor.current
        } else {
            DispatchQueue.main.sync {
                cursorObj = NSCursor.currentSystem ?? NSCursor.current
            }
        }

        let activeScale: CGFloat = {
            if let hit = currentSlots.first(where: { $0.logicalBounds.contains(globalPt) }) ?? currentSlots.first,
               hit.logicalBounds.width > 0 {
                return max(1.0, min(2.0, CGFloat(hit.pixelWidth) / hit.logicalBounds.width))
            }
            return 1.0
        }()

        var shapeId: UInt32 = 1
        if let cur = cursorObj, let extracted = Self.extractRgbaShape(from: cur, scale: activeScale) {
            shapeId = extracted.id
            if !sentShapes.contains(shapeId) {
                sentShapes.insert(shapeId)
                onCursorShape?(shapeId, extracted.w, extracted.h, extracted.hotX, extracted.hotY, extracted.rgba)
            }
        }

        for g in currentSlots {
            let inside = g.logicalBounds.contains(globalPt)
            let scaleX = g.logicalBounds.width > 0 ? Double(g.pixelWidth) / Double(g.logicalBounds.width) : 1.0
            let scaleY = g.logicalBounds.height > 0 ? Double(g.pixelHeight) / Double(g.logicalBounds.height) : 1.0
            let px = Int32(((Double(globalPt.x - g.logicalBounds.origin.x)) * scaleX).rounded())
            let py = Int32(((Double(globalPt.y - g.logicalBounds.origin.y)) * scaleY).rounded())
            let slotVis = visible && inside
            let tup = (shapeId, slotVis, px, py)
            if let prev = lastStatePerSlot[g.slot],
               prev.0 == tup.0 && prev.1 == tup.1 && prev.2 == tup.2 && prev.3 == tup.3 {
                continue
            }
            lastStatePerSlot[g.slot] = tup
            onCursorState?(shapeId, slotVis, px, py, g.slot)
        }
    }

    private struct ExtractedShape {
        let id: UInt32
        let w: UInt16
        let h: UInt16
        let hotX: Int16
        let hotY: Int16
        let rgba: Data
    }

    private static func extractRgbaShape(from cursor: NSCursor, scale: CGFloat) -> ExtractedShape? {
        let img = cursor.image
        let logicalSize = img.size
        guard logicalSize.width >= 1, logicalSize.height >= 1 else { return nil }
        let w = min(128, max(1, Int((logicalSize.width * scale).rounded())))
        let h = min(128, max(1, Int((logicalSize.height * scale).rounded())))
        let scaleX = CGFloat(w) / logicalSize.width
        let scaleY = CGFloat(h) / logicalSize.height
        let hot = cursor.hotSpot
        let hotX = Int16(clamping: Int((hot.x * scaleX).rounded()))
        let hotY = Int16(clamping: Int((hot.y * scaleY).rounded()))

        var rgba = Data(count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            var rect = CGRect(x: 0, y: 0, width: w, height: h)
            guard let cgImg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
                return false
            }
            ctx.draw(cgImg, in: rect)

            // Convert premultiplied RGBA -> straight alpha RGBA as required by `nya.v1.CursorShape`.
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for i in stride(from: 0, to: w * h * 4, by: 4) {
                let a = ptr[i + 3]
                if a > 0 && a < 255 {
                    ptr[i + 0] = UInt8(min(255, Int(ptr[i + 0]) * 255 / Int(a)))
                    ptr[i + 1] = UInt8(min(255, Int(ptr[i + 1]) * 255 / Int(a)))
                    ptr[i + 2] = UInt8(min(255, Int(ptr[i + 2]) * 255 / Int(a)))
                }
            }
            return true
        }
        guard ok else { return nil }

        // FNV-1a 32-bit hash over dimensions, hotspot, and pixels.
        var hash: UInt32 = 2166136261
        let mix: (UInt8) -> Void = { b in
            hash ^= UInt32(b)
            hash = hash &* 16777619
        }
        mix(UInt8(w & 0xFF)); mix(UInt8(h & 0xFF))
        mix(UInt8(bitPattern: Int8(clamping: Int(hotX))))
        mix(UInt8(bitPattern: Int8(clamping: Int(hotY))))
        for i in stride(from: 0, to: rgba.count, by: 4) {
            mix(rgba[i]); mix(rgba[i + 1]); mix(rgba[i + 2]); mix(rgba[i + 3])
        }
        if hash == 0 { hash = 1 }
        return ExtractedShape(id: hash, w: UInt16(w), h: UInt16(h), hotX: hotX, hotY: hotY, rgba: rgba)
    }
}
