import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.graphics

struct VirtualScreenSpec: Equatable {
    let width: Int
    let height: Int
    let refreshHz: Double
    let hiDPI: Bool
}

/// Dynamic Objective-C runtime wrapper for macOS `CGVirtualDisplay` (1–4 virtual displays,
/// instant window-following resolution resize, 15s disconnect grace restore) and full
/// Privacy Screen (blackout shield + hardware display brightness zeroing & restoration +
/// `CGEventTap` local keyboard/trackpad/mouse blocking).
final class VirtualDisplayAndPrivacy {
    private struct ActiveVirtualScreen {
        let object: NSObject
        let displayId: CGDirectDisplayID
        var spec: VirtualScreenSpec
    }

    private var virtualScreens: [ActiveVirtualScreen] = []
    private var blackoutWindows: [NSWindow] = []
    private var eventTap: CFMachPort?
    private var savedBrightness: [CGDirectDisplayID: Float] = [:]
    private var brightnessDimmed = false
    private var disconnectRestoreWork: DispatchWorkItem?

    var onDisplaysChanged: (() -> Void)?

    // Dynamic DisplayServices symbols (`DisplayServicesGetBrightness` / `DisplayServicesSetBrightness`)
    // used by macOS Control Center on Apple Silicon & Intel Macs.
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let displayServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    }()
    private static let dsGetBrightness: GetBrightnessFn? = {
        guard let h = displayServicesHandle, let sym = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(sym, to: GetBrightnessFn.self)
    }()
    private static let dsSetBrightness: SetBrightnessFn? = {
        guard let h = displayServicesHandle, let sym = dlsym(h, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(sym, to: SetBrightnessFn.self)
    }()

    static var isVirtualDisplaySupported: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    var activeVirtualDisplayIds: [CGDirectDisplayID] {
        virtualScreens.map { $0.displayId }
    }

    deinit {
        restoreEverythingImmediately()
    }

    /// Apply `DisplaySetup` from the controlling client (`virtual_screens`, `physical_off`, `block_local_input`).
    func applyDisplaySetup(_ cfg: [String: Any]) {
        DispatchQueue.main.async {
            self.applyDisplaySetupOnMain(cfg)
        }
    }

    /// Synchronous variant called on the daemon IPC reader thread so that a subsequent
    /// `START_CAPTURE` packet always sees the created/updated/destroyed virtual displays.
    func applyDisplaySetupSync(_ cfg: [String: Any]) {
        if Thread.isMainThread {
            applyDisplaySetupOnMain(cfg)
        } else {
            DispatchQueue.main.sync {
                self.applyDisplaySetupOnMain(cfg)
            }
        }
    }

    private func applyDisplaySetupOnMain(_ cfg: [String: Any]) {
        self.disconnectRestoreWork?.cancel()
        self.disconnectRestoreWork = nil

        if cfg["restore_now"] as? Bool == true {
            self.restoreEverythingImmediately()
            return
        }

        let rawScreens = (cfg["virtual_screens"] as? [[String: Any]]) ?? []
        let specs: [VirtualScreenSpec] = rawScreens.prefix(4).map { item in
            let w = max(640, min(7680, (item["width"] as? Int ?? 1920) & ~1))
            let h = max(480, min(4320, (item["height"] as? Int ?? 1080) & ~1))
            let hz = Double(max(30, min(240, item["refresh_hz"] as? Int ?? 60)))
            let scale = item["scale_percent"] as? Int ?? 0
            let hiDPI = scale >= 150 || (scale == 0 && w >= 2560 && h >= 1440)
            return VirtualScreenSpec(width: w, height: h, refreshHz: hz, hiDPI: hiDPI)
        }

        self.reconcileVirtualDisplays(specs: specs)

        let physicalOff = (cfg["physical_off"] as? Bool ?? false) && !self.virtualScreens.isEmpty
        let blockInput = cfg["block_local_input"] as? Bool ?? false

        self.setPrivacyOverlay(enabled: physicalOff)
        self.setBlockLocalInput(enabled: blockInput)
    }

    /// Called when the last client disconnects: immediately restores local keyboard/mouse and
    /// physical screen visibility/brightness so nobody at the Mac is locked out.
    /// When `immediate` is true (clean user disconnect / host kick), destroys virtual displays
    /// right away; otherwise schedules teardown after 15 seconds (cancelled if the client
    /// reconnects quickly after a network hiccup or route switch).
    func handleClientDisconnected(immediate: Bool = false) {
        DispatchQueue.main.async {
            self.setBlockLocalInput(enabled: false)
            self.setPrivacyOverlay(enabled: false)

            guard !self.virtualScreens.isEmpty else { return }
            self.disconnectRestoreWork?.cancel()
            self.disconnectRestoreWork = nil

            if immediate {
                self.destroyAllVirtualDisplays()
                self.onDisplaysChanged?()
                return
            }

            let work = DispatchWorkItem { [weak me = self] in
                guard let me else { return }
                me.destroyAllVirtualDisplays()
                me.onDisplaysChanged?()
            }
            self.disconnectRestoreWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15), execute: work)
        }
    }

    func restoreEverythingImmediately() {
        if Thread.isMainThread {
            disconnectRestoreWork?.cancel()
            disconnectRestoreWork = nil
            setBlockLocalInput(enabled: false)
            setPrivacyOverlay(enabled: false)
            destroyAllVirtualDisplays()
        } else {
            DispatchQueue.main.sync {
                self.disconnectRestoreWork?.cancel()
                self.disconnectRestoreWork = nil
                self.setBlockLocalInput(enabled: false)
                self.setPrivacyOverlay(enabled: false)
                self.destroyAllVirtualDisplays()
            }
        }
    }

    // MARK: - CGVirtualDisplay Objective-C Runtime Creation & Dynamic Resize

    private func reconcileVirtualDisplays(specs: [VirtualScreenSpec]) {
        guard Self.isVirtualDisplaySupported else { return }
        var layoutChanged = false

        // Trim extra virtual displays if requested count decreased.
        while virtualScreens.count > specs.count {
            _ = virtualScreens.popLast()
            layoutChanged = true
        }

        // Resize existing virtual displays in-place or create new ones.
        for (idx, spec) in specs.enumerated() {
            if idx < virtualScreens.count {
                if virtualScreens[idx].spec != spec {
                    if Self.applyMode(to: virtualScreens[idx].object, spec: spec) {
                        virtualScreens[idx].spec = spec
                        layoutChanged = true
                    }
                }
            } else if let created = Self.createVirtualDisplay(index: idx + 1, spec: spec) {
                virtualScreens.append(created)
                layoutChanged = true
            }
        }

        if layoutChanged {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                self?.onDisplaysChanged?()
            }
        }
    }

    private static func createVirtualDisplay(index: Int, spec: VirtualScreenSpec) -> ActiveVirtualScreen? {
        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        let desc = descCls.init()
        desc.setValue("NyaRemote Virtual Display #\(index)", forKey: "name")
        desc.setValue(NSNumber(value: 7680), forKey: "maxPixelsWide")
        desc.setValue(NSNumber(value: 4320), forKey: "maxPixelsHigh")
        desc.setValue(NSValue(size: NSSize(width: 600, height: 340)), forKey: "sizeInMillimeters")
        desc.setValue(NSNumber(value: 0x4E59), forKey: "vendorID")
        desc.setValue(NSNumber(value: 0x5243), forKey: "productID")
        desc.setValue(NSNumber(value: index), forKey: "serialNum")
        let setQueueSel = NSSelectorFromString("setDispatchQueue:")
        if desc.responds(to: setQueueSel) {
            _ = desc.perform(setQueueSel, with: DispatchQueue.main)
        }

        let initWithDescSel = NSSelectorFromString("initWithDescriptor:")
        let rawDisp = dispCls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
        guard let allocated = rawDisp,
              allocated.responds(to: initWithDescSel),
              let disp = allocated.perform(initWithDescSel, with: desc)?.takeRetainedValue() as? NSObject else {
            return nil
        }

        guard applyMode(to: disp, spec: spec) else { return nil }
        let idNum = disp.value(forKey: "displayID") as? NSNumber
        let displayId = CGDirectDisplayID(idNum?.uint32Value ?? 0)
        guard displayId != 0 else { return nil }
        NSLog("[NyaVirtualDisplay] Created virtual display #%d (ID=%u, %dx%d @ %.0fHz, hiDPI=%d)", index, displayId, spec.width, spec.height, spec.refreshHz, spec.hiDPI ? 1 : 0)
        return ActiveVirtualScreen(object: disp, displayId: displayId, spec: spec)
    }

    private static func applyMode(to displayObj: NSObject, spec: VirtualScreenSpec) -> Bool {
        guard let settingsCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            return false
        }

        typealias InitModeIMP = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> AnyObject?
        let initSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let allocSel = NSSelectorFromString("alloc")

        func makeMode(w: Int, h: Int, hz: Double) -> AnyObject? {
            guard let raw = modeCls.perform(allocSel)?.takeUnretainedValue() else {
                return nil
            }
            guard let m = class_getInstanceMethod(type(of: raw), initSel) else { return nil }
            let imp = unsafeBitCast(method_getImplementation(m), to: InitModeIMP.self)
            return imp(raw, initSel, UInt(w), UInt(h), hz)
        }

        var modes: [AnyObject] = []
        if spec.hiDPI && spec.width >= 1280 && spec.height >= 720 {
            // Put logical half resolution first so macOS 2x HiDPI backs it with exact spec.width x spec.height pixels.
            if let logicalHalf = makeMode(w: spec.width / 2, h: spec.height / 2, hz: spec.refreshHz) {
                modes.append(logicalHalf)
            }
        }
        if let nativeMode = makeMode(w: spec.width, h: spec.height, hz: spec.refreshHz) {
            modes.append(nativeMode)
        }
        guard !modes.isEmpty else { return false }

        let settings = settingsCls.init()
        settings.setValue(NSNumber(value: spec.hiDPI ? 1 : 0), forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        guard displayObj.responds(to: applySel) else { return false }
        typealias ApplyIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        guard let m = class_getInstanceMethod(type(of: displayObj), applySel) else { return false }
        let imp = unsafeBitCast(method_getImplementation(m), to: ApplyIMP.self)
        return imp(displayObj, applySel, settings)
    }

    func destroyAllVirtualDisplays() {
        if !virtualScreens.isEmpty {
            NSLog("[NyaVirtualDisplay] Destroying %d virtual display(s)", virtualScreens.count)
            virtualScreens.removeAll()
        }
    }

    // MARK: - Privacy Screen: Blackout Overlay + Hardware Brightness Zero / Restore

    func setPrivacyOverlay(enabled: Bool) {
        let work = {
            if !enabled {
                for w in self.blackoutWindows {
                    w.orderOut(nil)
                    w.close()
                }
                self.blackoutWindows.removeAll()
                self.restorePhysicalBrightness()
                return
            }

            // Cover all physical displays (skipping our virtual displays).
            let virtIds = Set(self.activeVirtualDisplayIds)
            for w in self.blackoutWindows {
                w.orderOut(nil)
                w.close()
            }
            self.blackoutWindows.removeAll()

            for screen in NSScreen.screens {
                let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                    .map { CGDirectDisplayID($0.uint32Value) } ?? 0
                if virtIds.contains(id) {
                    continue
                }
                let win = NSWindow(
                    contentRect: screen.frame,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                win.title = "NyaPrivacyShield"
                win.isReleasedWhenClosed = false
                win.backgroundColor = .black
                win.isOpaque = true
                win.hasShadow = false
                win.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
                win.ignoresMouseEvents = true
                win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                win.orderFrontRegardless()
                self.blackoutWindows.append(win)
            }
            self.dimPhysicalBrightnessToZero(excludingVirtualIds: virtIds)
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func dimPhysicalBrightnessToZero(excludingVirtualIds virtIds: Set<CGDirectDisplayID>) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return }

        for i in 0..<Int(count) {
            let id = ids[i]
            if virtIds.contains(id) { continue }
            if savedBrightness[id] == nil, let cur = Self.getDisplayBrightness(id), cur > 0.02 {
                savedBrightness[id] = cur
            }
            _ = Self.setDisplayBrightness(id, value: 0.0)
        }
        brightnessDimmed = true
    }

    private func restorePhysicalBrightness() {
        guard brightnessDimmed || !savedBrightness.isEmpty else { return }
        for (id, level) in savedBrightness {
            _ = Self.setDisplayBrightness(id, value: level)
        }
        savedBrightness.removeAll()
        brightnessDimmed = false
    }

    private static func getDisplayBrightness(_ id: CGDirectDisplayID) -> Float? {
        var val: Float = 0
        if let fn = dsGetBrightness, fn(id, &val) == 0 {
            return val
        }
        var iter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iter) == KERN_SUCCESS {
            defer { IOObjectRelease(iter) }
            var svc = IOIteratorNext(iter)
            while svc != 0 {
                defer {
                    IOObjectRelease(svc)
                    svc = IOIteratorNext(iter)
                }
                if IODisplayGetFloatParameter(svc, 0, kIODisplayBrightnessKey as CFString, &val) == KERN_SUCCESS {
                    return val
                }
            }
        }
        return nil
    }

    private static func setDisplayBrightness(_ id: CGDirectDisplayID, value: Float) -> Bool {
        let clamped = min(1.0, max(0.0, value))
        if let fn = dsSetBrightness, fn(id, clamped) == 0 {
            return true
        }
        var ok = false
        var iter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iter) == KERN_SUCCESS {
            defer { IOObjectRelease(iter) }
            var svc = IOIteratorNext(iter)
            while svc != 0 {
                defer {
                    IOObjectRelease(svc)
                    svc = IOIteratorNext(iter)
                }
                if IODisplaySetFloatParameter(svc, 0, kIODisplayBrightnessKey as CFString, clamped) == KERN_SUCCESS {
                    ok = true
                }
            }
        }
        return ok
    }

    // MARK: - Local Keyboard / Mouse / Trackpad Blocker

    func setBlockLocalInput(enabled: Bool) {
        if !enabled {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                eventTap = nil
            }
            return
        }
        guard eventTap == nil else { return }

        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
        ]
        var mask: CGEventMask = 0
        for t in types {
            mask |= (1 << t.rawValue)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, userInfo in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let userInfo {
                    let me = Unmanaged<VirtualDisplayAndPrivacy>.fromOpaque(userInfo).takeUnretainedValue()
                    if let tap = me.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                }
                return nil
            }
            // Allow synthetic remote events tagged by `InputInjector` and block physical local HID input.
            if event.getIntegerValueField(.eventSourceUserData) == InputInjector.syntheticEventTag {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }

        if let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: cb,
            userInfo: selfPtr
        ) {
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.eventTap = tap
        }
    }
}
