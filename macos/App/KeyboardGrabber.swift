import AppKit
import ApplicationServices
import CoreGraphics

/// Intercepts macOS system shortcuts (Cmd+Tab, Cmd+Space, Cmd+Q, Cmd+H, etc.)
/// while a remote display window is active and keyboard-grab mode is enabled.
/// Always leaves `Ctrl+Option+Shift+<key>` untouched so local session hotkeys
/// (including `Ctrl+Option+Shift+Q` to ungrab) continue working.
final class KeyboardGrabber {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private weak var targetWindow: NSWindow?
    private var onKey: ((UInt16, Bool) -> Void)?
    private var onHotkey: ((UInt16) -> Bool)?

    private(set) var isActive: Bool = false

    func start(
        window: NSWindow,
        promptIfDenied: Bool = true,
        onHotkey: @escaping (UInt16) -> Bool,
        onKey: @escaping (UInt16, Bool) -> Void
    ) -> Bool {
        stop()
        guard AXIsProcessTrusted() else {
            if promptIfDenied {
                promptAccessibilityPermission()
            }
            return false
        }

        self.targetWindow = window
        self.onHotkey = onHotkey
        self.onKey = onKey

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let grabber = Unmanaged<KeyboardGrabber>.fromOpaque(userInfo).takeUnretainedValue()
                return grabber.handleTapEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = src
        self.isActive = true
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        targetWindow = nil
        onKey = nil
        onHotkey = nil
        isActive = false
    }

    deinit {
        stop()
    }

    private func handleTapEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard isActive, NSApp.isActive, targetWindow?.isKeyWindow == true else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        // Keep Ctrl+Option+Shift+<key> local for session hotkeys (ungrab, pin bar, etc.).
        let isSessionChord =
            flags.contains(.maskControl)
            && flags.contains(.maskAlternate)
            && flags.contains(.maskShift)

        if type == .keyDown && isSessionChord {
            if onHotkey?(keyCode) == true {
                return nil
            }
        }

        // Only swallow events that macOS would otherwise steal (Command combos,
        // Globe/Fn, or Mission Control keys); normal keys pass through to NSView.
        if type == .keyDown || type == .keyUp {
            if flags.contains(.maskCommand) {
                onKey?(keyCode, type == .keyDown)
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func promptAccessibilityPermission() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "需要辅助功能权限以捕获系统快捷键"
            alert.informativeText = "启用键盘捕获（拦截 Cmd+Tab、Cmd+Space 等快捷键发往远程电脑）需要在“系统设置 → 隐私与安全性 → 辅助功能”中勾选 NyaRemoteControl。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}
