import AppKit
import Foundation

/// Minimal frosted-glass floating progress window displayed while `nya-updater`
/// replaces `NyaRemoteControl.app` and restarts the background host service.
///
/// Spawned outside the `.app` bundle via `launchctl bootstrap gui/<uid>` so it
/// stays visible smoothly across the main app exit and relaunch, without adding
/// a second Dock icon (`.accessory`).
final class UpdateHudDelegate: NSObject, NSApplicationDelegate {
    private let statusFilePath: String
    private let initialFrom: String
    private let initialTo: String
    private let iconPath: String?
    private let hudPlistPath: String?
    private let cleanupAppPath: String?

    private var window: NSWindow!
    private var versionLabel: NSTextField!
    private var stepLabel: NSTextField!
    private var progressBar: NSProgressIndicator!
    private var closeButton: NSButton!
    private var pollTimer: Timer?
    private var lastUpdateAt = Date()
    private var lastRawJson = ""
    private var finished = false

    init(
        statusFilePath: String,
        from: String,
        to: String,
        iconPath: String?,
        hudPlistPath: String?,
        cleanupAppPath: String?
    ) {
        self.statusFilePath = statusFilePath
        self.initialFrom = from
        self.initialTo = to
        self.iconPath = iconPath
        self.hudPlistPath = hudPlistPath
        self.cleanupAppPath = cleanupAppPath
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        window.center()
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)

        pollOnce()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.pollOnce()
        }
    }

    private func buildWindow() {
        let width: CGFloat = 390
        let height: CGFloat = 128
        let rect = NSRect(x: 0, y: 0, width: width, height: height)

        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let blur = NSVisualEffectView(frame: rect)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 14
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 0.5
        blur.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        panel.contentView = blur

        // App icon
        let iconView = NSImageView(frame: NSRect(x: 20, y: height - 66, width: 44, height: 44))
        let resolvedIcon = iconPath ?? Bundle.main.resourceURL?.appendingPathComponent("AppIcon.icns").path
        if let path = resolvedIcon, let img = NSImage(contentsOfFile: path) {
            iconView.image = img
        } else if let sym = NSImage(systemSymbolName: "arrow.triangle.2.circlepath.circle.fill", accessibilityDescription: nil) {
            iconView.image = sym
            iconView.contentTintColor = .controlAccentColor
        }
        iconView.imageScaling = .scaleProportionallyUpOrDown
        blur.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: "正在更新 NyaRemoteControl")
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.frame = NSRect(x: 76, y: height - 42, width: width - 96, height: 22)
        blur.addSubview(titleLabel)

        let verText = (!initialFrom.isEmpty && !initialTo.isEmpty) ? "\(initialFrom) → \(initialTo)" : "正在安装新版本"
        versionLabel = NSTextField(labelWithString: verText)
        versionLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.frame = NSRect(x: 76, y: height - 61, width: width - 96, height: 18)
        blur.addSubview(versionLabel)

        progressBar = NSProgressIndicator(frame: NSRect(x: 22, y: 42, width: width - 44, height: 8))
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.doubleValue = 12
        progressBar.style = .bar
        blur.addSubview(progressBar)

        stepLabel = NSTextField(labelWithString: "正在准备更新…")
        stepLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        stepLabel.textColor = .secondaryLabelColor
        stepLabel.lineBreakMode = .byTruncatingTail
        stepLabel.frame = NSRect(x: 22, y: 16, width: width - 94, height: 18)
        blur.addSubview(stepLabel)

        closeButton = NSButton(title: "关闭", target: self, action: #selector(handleClose))
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.frame = NSRect(x: width - 72, y: 12, width: 52, height: 24)
        closeButton.isHidden = true
        blur.addSubview(closeButton)

        self.window = panel
    }

    private func pollOnce() {
        if finished { return }

        if let data = try? Data(contentsOf: URL(fileURLWithPath: statusFilePath)),
           let raw = String(data: data, encoding: .utf8),
           raw != lastRawJson,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lastRawJson = raw
            lastUpdateAt = Date()

            let from = obj["from"] as? String ?? initialFrom
            let to = obj["to"] as? String ?? initialTo
            if !from.isEmpty && !to.isEmpty {
                versionLabel.stringValue = "\(from) → \(to)"
            }
            if let pct = obj["progress"] as? Double {
                progressBar.doubleValue = max(0, min(100, pct))
            } else if let pct = obj["progress"] as? Int {
                progressBar.doubleValue = Double(max(0, min(100, pct)))
            }
            if let step = obj["step"] as? String, !step.isEmpty {
                stepLabel.stringValue = step
            }
            let done = obj["done"] as? Bool ?? false
            let ok = obj["ok"] as? Bool ?? true
            if done {
                finished = true
                pollTimer?.invalidate()
                pollTimer = nil
                if ok {
                    progressBar.doubleValue = 100
                    stepLabel.textColor = .systemGreen
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                        self?.cleanupAndExit()
                    }
                } else {
                    stepLabel.textColor = .systemRed
                    closeButton.isHidden = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
                        self?.cleanupAndExit()
                    }
                }
            }
            return
        }

        // Safety timeout: never leave a stale floating HUD on screen forever.
        if Date().timeIntervalSince(lastUpdateAt) > 90 {
            finished = true
            pollTimer?.invalidate()
            cleanupAndExit()
        }
    }

    @objc private func handleClose() {
        cleanupAndExit()
    }

    private func cleanupAndExit() {
        if let p = hudPlistPath {
            try? FileManager.default.removeItem(atPath: p)
        }
        if let appPath = cleanupAppPath, appPath.contains("nya-update-") {
            try? FileManager.default.removeItem(atPath: appPath)
        }
        if let icon = iconPath, icon.contains("nya-update-") {
            try? FileManager.default.removeItem(atPath: icon)
        }
        if let me = Bundle.main.executablePath,
           URL(fileURLWithPath: me).lastPathComponent.hasPrefix("nya-update-hud") {
            try? FileManager.default.removeItem(atPath: me)
        }
        NSApp.terminate(nil)
    }
}

func runUpdateHudApp(arguments: [String]) {
    func argValue(_ flag: String) -> String? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else { return nil }
        return arguments[idx + 1]
    }
    guard let statusPath = argValue("--update-hud") else { return }
    let from = argValue("--from") ?? ""
    let to = argValue("--to") ?? ""
    let iconPath = argValue("--icon")
    let plistPath = argValue("--plist")
    let cleanupAppPath = argValue("--cleanup-app")

    let app = NSApplication.shared
    let delegate = UpdateHudDelegate(
        statusFilePath: statusPath,
        from: from,
        to: to,
        iconPath: iconPath,
        hudPlistPath: plistPath,
        cleanupAppPath: cleanupAppPath
    )
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

/// Stages a detached copy of the current `.app` bundle (preserving its Developer ID + Hardened Runtime
/// `Info.plist` & `_CodeSignature` seal on Apple Silicon!) outside `/Applications` and bootstraps an
/// independent one-shot `gui/<uid>/com.nyaremote.updatehud` job under `launchd` so the progress HUD
/// stays smoothly visible while the main app quits and is replaced.
func launchDetachedUpdateHud(statusFile: String, from: String, to: String) {
    guard let exePath = Bundle.main.executablePath else { return }
    let uid = geteuid()
    let pid = ProcessInfo.processInfo.processIdentifier
    let workDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("nya-update-\(uid)", isDirectory: true)
    try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

    // Clean up any stale HUD artifacts left over from previous updates.
    if let entries = try? FileManager.default.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil) {
        for item in entries {
            let name = item.lastPathComponent
            if name.hasPrefix("nya-update-hud-") || name.hasPrefix("AppIcon-") || name.hasPrefix("NyaUpdateHud-") {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    let launchExePath: String
    var stagedIconPath: String? = nil
    var cleanupAppPath: String? = nil

    if Bundle.main.bundleURL.pathExtension.lowercased() == "app" {
        // Clone the entire signed `.app` bundle (APFS copy-on-write: < 5ms, ~0 extra disk space)
        // so macOS AMFI / Hardened Runtime validates `Info.plist` and `_CodeSignature` cleanly.
        let stagedApp = workDir.appendingPathComponent("NyaUpdateHud-\(pid).app", isDirectory: true)
        try? FileManager.default.removeItem(at: stagedApp)
        do {
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: stagedApp)
        } catch {
            ClientLogger.log("[UpdateHUD] Failed to clone .app bundle: \(error.localizedDescription)")
            return
        }
        let exeName = URL(fileURLWithPath: exePath).lastPathComponent
        launchExePath = stagedApp.appendingPathComponent("Contents/MacOS/\(exeName)").path
        cleanupAppPath = stagedApp.path
    } else {
        // Development `swift run` fallback (unsigned bare executable without `.app` bundle).
        let hudBin = workDir.appendingPathComponent("nya-update-hud-\(pid)")
        try? FileManager.default.removeItem(at: hudBin)
        do {
            try FileManager.default.copyItem(atPath: exePath, toPath: hudBin.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hudBin.path)
        } catch {
            ClientLogger.log("[UpdateHUD] Failed to stage HUD binary: \(error.localizedDescription)")
            return
        }
        launchExePath = hudBin.path
        if let bundledIcon = Bundle.main.resourceURL?.appendingPathComponent("AppIcon.icns"),
           FileManager.default.fileExists(atPath: bundledIcon.path) {
            let dstIcon = workDir.appendingPathComponent("AppIcon-\(pid).icns")
            try? FileManager.default.removeItem(at: dstIcon)
            if (try? FileManager.default.copyItem(at: bundledIcon, to: dstIcon)) != nil {
                stagedIconPath = dstIcon.path
            }
        }
    }

    let label = "com.nyaremote.updatehud"
    let plistUrl = workDir.appendingPathComponent("\(label).plist")
    var argv: [String] = [
        launchExePath,
        "--update-hud", statusFile,
        "--from", from,
        "--to", to,
        "--plist", plistUrl.path,
    ]
    if let icon = stagedIconPath {
        argv.append(contentsOf: ["--icon", icon])
    }
    if let appPath = cleanupAppPath {
        argv.append(contentsOf: ["--cleanup-app", appPath])
    }

    func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    let argsXml = argv.map { "        <string>\(xmlEscape($0))</string>" }.joined(separator: "\n")
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>\(label)</string>
        <key>ProgramArguments</key>
        <array>
    \(argsXml)
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <false/>
        <key>AbandonProcessGroup</key>
        <true/>
    </dict>
    </plist>
    """

    do {
        try plist.write(to: plistUrl, atomically: true, encoding: .utf8)
    } catch {
        ClientLogger.log("[UpdateHUD] Failed to write plist: \(error.localizedDescription)")
        return
    }

    let domain = "gui/\(uid)"
    let bootout = Process()
    bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    bootout.arguments = ["bootout", "\(domain)/\(label)"]
    bootout.standardOutput = FileHandle.nullDevice
    bootout.standardError = FileHandle.nullDevice
    try? bootout.run()
    bootout.waitUntilExit()

    let boot = Process()
    boot.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    boot.arguments = ["bootstrap", domain, plistUrl.path]
    boot.standardOutput = FileHandle.nullDevice
    boot.standardError = FileHandle.nullDevice
    do {
        try boot.run()
        boot.waitUntilExit()
        ClientLogger.log("[UpdateHUD] launchctl bootstrap status=\(boot.terminationStatus)")
    } catch {
        ClientLogger.log("[UpdateHUD] launchctl bootstrap failed: \(error.localizedDescription)")
    }
}
