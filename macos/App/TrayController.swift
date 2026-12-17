import AppKit

struct TraySessionMenuEntry {
    let id: UUID
    let title: String
    let pathShort: String
    let displaySlots: [(slot: UInt32, label: String)]
    let isActive: Bool
}

/// Menu bar status item (`NSStatusItem`) with a crisp monochrome template
/// cat-ear monitor icon matching the official NyaRemoteControl mark, plus
/// dynamic multi-session window navigation & Dock menu builder.
final class TrayController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let onShowLauncher: () -> Void
    private let sessionsProvider: () -> [TraySessionMenuEntry]
    private let onFocusSession: (UUID, UInt32?) -> Void
    private let onDisconnectSession: (UUID) -> Void
    private let onDisconnectAll: () -> Void
    private let onMergeTabs: () -> Void
    private let onQuit: () -> Void

    init(
        onShowLauncher: @escaping () -> Void,
        sessionsProvider: @escaping () -> [TraySessionMenuEntry],
        onFocusSession: @escaping (UUID, UInt32?) -> Void,
        onDisconnectSession: @escaping (UUID) -> Void,
        onDisconnectAll: @escaping () -> Void,
        onMergeTabs: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.onShowLauncher = onShowLauncher
        self.sessionsProvider = sessionsProvider
        self.onFocusSession = onFocusSession
        self.onDisconnectSession = onDisconnectSession
        self.onDisconnectAll = onDisconnectAll
        self.onMergeTabs = onMergeTabs
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = Self.makeCatMonitorTemplateIcon()
            button.toolTip = "NyaRemoteControl"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populateMenu(menu, includeQuit: true)
    }

    func buildDockMenu() -> NSMenu {
        let menu = NSMenu()
        populateMenu(menu, includeQuit: false)
        return menu
    }

    private func populateMenu(_ menu: NSMenu, includeQuit: Bool) {
        let showItem = NSMenuItem(title: "打开主界面 (NyaRemoteControl)", action: #selector(handleShowLauncher), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let sessions = sessionsProvider()
        if !sessions.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: "正在连接的远程设备（\(sessions.count) 台）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for s in sessions {
                let label = s.pathShort.isEmpty ? s.title : "\(s.title)（\(s.pathShort)）"
                let item = NSMenuItem(title: label, action: #selector(handleFocusSession(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = s.id
                item.state = s.isActive ? .on : .off

                let sub = NSMenu(title: s.title)
                if s.displaySlots.count <= 1 {
                    let focusSub = NSMenuItem(title: "切换到此窗口", action: #selector(handleFocusSession(_:)), keyEquivalent: "")
                    focusSub.target = self
                    focusSub.representedObject = s.id
                    sub.addItem(focusSub)
                } else {
                    for ds in s.displaySlots {
                        let dsItem = NSMenuItem(title: "切换到：\(ds.label)", action: #selector(handleFocusSessionSlot(_:)), keyEquivalent: "")
                        dsItem.target = self
                        dsItem.representedObject = [s.id.uuidString, "\(ds.slot)"]
                        sub.addItem(dsItem)
                    }
                }
                sub.addItem(.separator())
                let discItem = NSMenuItem(title: "断开此连接", action: #selector(handleDisconnectSession(_:)), keyEquivalent: "")
                discItem.target = self
                discItem.representedObject = s.id
                sub.addItem(discItem)

                item.submenu = sub
                menu.addItem(item)
            }

            if sessions.count >= 2 {
                menu.addItem(.separator())
                let mergeItem = NSMenuItem(title: "合并所有远程窗口为标签页", action: #selector(handleMergeTabs), keyEquivalent: "")
                mergeItem.target = self
                menu.addItem(mergeItem)

                let discAllItem = NSMenuItem(title: "断开全部远程连接", action: #selector(handleDisconnectAll), keyEquivalent: "")
                discAllItem.target = self
                menu.addItem(discAllItem)
            }
        }

        if includeQuit {
            menu.addItem(.separator())
            let quitItem = NSMenuItem(title: "退出", action: #selector(handleQuit), keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)
        }
    }

    @objc private func handleShowLauncher() { onShowLauncher() }
    @objc private func handleMergeTabs() { onMergeTabs() }
    @objc private func handleDisconnectAll() { onDisconnectAll() }
    @objc private func handleQuit() { onQuit() }

    @objc private func handleFocusSession(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onFocusSession(id, nil)
        }
    }

    @objc private func handleFocusSessionSlot(_ sender: NSMenuItem) {
        if let arr = sender.representedObject as? [String],
           arr.count == 2,
           let id = UUID(uuidString: arr[0]),
           let slot = UInt32(arr[1]) {
            onFocusSession(id, slot)
        }
    }

    @objc private func handleDisconnectSession(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onDisconnectSession(id)
        }
    }

    /// Vector template icon (18x18pt) using the same 108-unit coordinates as `common/scripts/gen-icons.py`.
    private static func makeCatMonitorTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            // Map 24..84 (60 units) -> 0..18pt
            let view0: CGFloat = 24.0
            let scale = rect.width / 60.0
            func pt(_ u: CGFloat, _ v: CGFloat) -> NSPoint {
                NSPoint(x: (u - view0) * scale, y: (v - view0) * scale)
            }
            func poly(_ coords: [(CGFloat, CGFloat)]) -> NSBezierPath {
                let p = NSBezierPath()
                if let first = coords.first {
                    p.move(to: pt(first.0, first.1))
                    for c in coords.dropFirst() { p.line(to: pt(c.0, c.1)) }
                    p.close()
                }
                return p
            }

            // Monitor bezel with hollow screen (even-odd winding)
            let bezel = NSBezierPath()
            let outer = NSRect(
                x: (28 - view0) * scale,
                y: (36 - view0) * scale,
                width: 52 * scale,
                height: 32 * scale
            )
            let inner = NSRect(
                x: (34 - view0) * scale,
                y: (40 - view0) * scale,
                width: 40 * scale,
                height: 22 * scale
            )
            bezel.appendRoundedRect(outer, xRadius: 4 * scale, yRadius: 4 * scale)
            bezel.appendRect(inner)
            bezel.windingRule = .evenOdd
            bezel.fill()

            // Cat ears
            poly([(36, 38), (41, 26), (47, 38)]).fill()
            poly([(61, 38), (67, 26), (72, 38)]).fill()

            // Stand & base
            poly([(48, 68), (60, 68), (62, 76), (46, 76)]).fill()
            NSBezierPath(rect: NSRect(
                x: (42 - view0) * scale,
                y: (76 - view0) * scale,
                width: 24 * scale,
                height: 3.5 * scale
            )).fill()

            // Cursor inside screen
            poly([(50, 44), (50, 58), (53.5, 54.5), (56, 60), (58.5, 59), (56, 53.5), (61, 53.5)]).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}
