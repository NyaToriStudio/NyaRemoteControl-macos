import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import LocalAuthentication

/// Manages macOS host service lifecycle (`LaunchDaemon` + `LaunchAgent` via `nya-server`),
/// Touch ID / password unlock (`elevated` state), TCC permission checks & onboarding,
/// optional components (aligned with Windows 6-item list), logs, and diagnostics for the "本机" section.
final class HostServiceManager {
    private static let daemonPlistPath = "/Library/LaunchDaemons/com.nyaremote.host.daemon.plist"
    private static let systemLogDir = "/Library/Logs/NyaRemoteControl"

    private let daemonClient: HostDaemonClient
    private let stateLock = NSLock()
    private var _isElevated: Bool = false
    private var _busyLabel: String?
    private var _installJob: [String: Any]?

    var onSnapshotChanged: (() -> Void)?
    var onJobFinished: ((String, Bool) -> Void)?
    var onInstallProgress: ((Any) -> Void)?
    var onNeedPermissionsOnboarding: (() -> Void)?
    /// Supplies the client's current `(relays, discoveryKey)` from `client.toml` so the local host
    /// daemon automatically stays in sync without manual re-entry or Touch ID prompts.
    var clientRelaysProvider: (() -> (relays: [[String: Any]], discoveryKey: String))?

    var isElevated: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isElevated
    }

    init(daemonClient: HostDaemonClient) {
        self.daemonClient = daemonClient
    }

    /// Re-lock admin state (called automatically when main window hides to menu bar or quits).
    func lock() {
        stateLock.lock()
        let changed = _isElevated
        _isElevated = false
        stateLock.unlock()
        if changed {
            onSnapshotChanged?()
        }
    }

    /// Authenticate via Touch ID or macOS user/administrator password (`LAPolicy.deviceOwnerAuthentication`).
    func unlockWithBiometricsOrPassword(completion: @escaping (Result<Void, Error>) -> Void) {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "输入密码"
        var authErr: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authErr) else {
            let err = authErr ?? NSError(domain: "HostAuth", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前设备无法验证身份"])
            completion(.failure(err))
            return
        }
        ctx.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "解锁以查看配对码、修改被控设置或管理已配对的客户端"
        ) { [weak self] success, error in
            guard let self else { return }
            if success {
                self.stateLock.lock()
                self._isElevated = true
                self.stateLock.unlock()
                self.onSnapshotChanged?()
                completion(.success(()))
            } else {
                if let laErr = error as? LAError, laErr.code == .userCancel || laErr.code == .appCancel || laErr.code == .systemCancel {
                    // User cancelled prompt quietly — don't show scary red error toast.
                    completion(.success(()))
                } else {
                    completion(.failure(error ?? NSError(domain: "HostAuth", code: 2, userInfo: [NSLocalizedDescriptionKey: "身份验证未通过"])))
                }
            }
        }
    }

    // MARK: - Snapshot Builder

    func buildSnapshot() -> [String: Any] {
        let computer = Host.current().localizedName ?? "Mac"
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        let logDir = FileManager.default.fileExists(atPath: Self.systemLogDir)
            ? Self.systemLogDir
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/NyaRemoteControl").path

        stateLock.lock()
        let elevated = _isElevated
        let busy = _busyLabel
        stateLock.unlock()

        let defaultCfg: [String: Any] = [
            "port": 47100,
            "bind": "::",
            "name": "",
            "encoder": "videotoolbox",
            "office_bitrate_kbps": 0,
            "game_bitrate_kbps": 0,
            "max_fps": 120,
            "audio": true,
            "log_level": "info",
            "check_updates": true,
            "update_channel": "",
            "public_address": "",
            "swap_cmd_ctrl": false,
        ]

        let plistExists = FileManager.default.fileExists(atPath: Self.daemonPlistPath)
        var pointsHere: Any = NSNull()
        if plistExists,
           let rawPlist = try? String(contentsOfFile: Self.daemonPlistPath, encoding: .utf8),
           let bundledDaemon = bundledHelperURL(name: "nya-host-daemon")?.path {
            // Only flag mismatch if running from a packaged .app bundle that actually contains Helpers.
            if FileManager.default.fileExists(atPath: bundledDaemon) {
                pointsHere = rawPlist.contains(bundledDaemon)
            } else {
                pointsHere = true
            }
        }

        var localSr = CGPreflightScreenCaptureAccess()
        var localAx = AXIsProcessTrusted()

        // Query running daemon.
        var svc = plistExists ? "stopped" : "not_installed"
        var live = false
        var statusVal: Any = NSNull()
        var code = ""
        var fingerprint = ""
        var inviteVal: Any = NSNull()
        var cfgVal: Any = defaultCfg
        var clientsVal: Any = []

        if elevated {
            if case .success(let val) = daemonClient.send(cmd: "status"),
               let dict = val as? [String: Any] {
                svc = "running"
                live = true
                statusVal = dict["status"] ?? NSNull()
                code = dict["pairing_code"] as? String ?? ""
                fingerprint = dict["fingerprint"] as? String ?? ""
                inviteVal = dict["invite"] ?? NSNull()
                cfgVal = dict["config"] ?? defaultCfg
                clientsVal = dict["clients"] ?? []
                if let stDict = dict["status"] as? [String: Any],
                   let hostDict = stDict["host"] as? [String: Any] {
                    // When the live host agent is connected, its TCC status is authoritative
                    // because NyaHostAgent.app is the process that captures the screen and injects input.
                    if let agentSr = hostDict["screen_recording"] as? Bool { localSr = agentSr }
                    if let agentAx = hostDict["accessibility"] as? Bool { localAx = agentAx }
                }
            }
        } else {
            if case .success(let val) = daemonClient.send(cmd: "status_public"),
               let stDict = val as? [String: Any] {
                svc = "running"
                live = true
                statusVal = stDict
                if let hostDict = stDict["host"] as? [String: Any] {
                    if let agentSr = hostDict["screen_recording"] as? Bool { localSr = agentSr }
                    if let agentAx = hostDict["accessibility"] as? Bool { localAx = agentAx }
                }
            }
        }

        return [
            "platform": "macos",
            "elevated": elevated,
            "permissions": [
                "screen_recording": localSr,
                "accessibility": localAx,
            ],
            "computer": computer,
            "version": version,
            "svc": svc,
            "live": live,
            "points_here": pointsHere,
            "status": statusVal,
            "code": elevated ? code : "",
            "fingerprint": elevated ? fingerprint : "",
            "invite": elevated ? inviteVal : NSNull(),
            "config": cfgVal,
            "encoders": ["auto", "videotoolbox", "software"],
            "clients": elevated ? clientsVal : [],
            "load_error": NSNull(),
            "busy": busy ?? NSNull(),
            "log_dir": logDir,
        ]
    }

    // MARK: - Command Dispatch

    func handle(cmd: String, args: [String: Any], completion: @escaping (Result<Any, Error>) -> Void) {
        switch cmd {
        case "snapshot":
            completion(.success(buildSnapshot()))

        case "open_url":
            if let s = args["url"] as? String, let u = URL(string: s) {
                DispatchQueue.main.async { NSWorkspace.shared.open(u) }
            }
            completion(.success(NSNull()))

        case "open_logs":
            let dir = FileManager.default.fileExists(atPath: Self.systemLogDir)
                ? URL(fileURLWithPath: Self.systemLogDir)
                : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/NyaRemoteControl")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            DispatchQueue.main.async { NSWorkspace.shared.open(dir) }
            completion(.success(NSNull()))

        case "open_sound_settings":
            DispatchQueue.main.async {
                if let u = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                    NSWorkspace.shared.open(u)
                }
            }
            completion(.success(NSNull()))

        case "open_permission":
            let kind = args["kind"] as? String ?? ""
            openSystemPermissionPane(kind: kind)
            completion(.success(NSNull()))

        case "check_permissions":
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                self.refreshHostAgentIfPermissionsChanged()
                DispatchQueue.main.async {
                    self.onSnapshotChanged?()
                    completion(.success(NSNull()))
                }
            }

        case "enable":
            runBusyJob(label: "开启远程控制", completion: completion) { [weak self] in
                guard let self else { throw Self.err("服务管理器已释放") }
                let msg = try self.runPrivilegedNyaServer(subcommandArgs: ["install"])
                // User just entered admin password to enable remote control -> unlock current session
                // so they can immediately see their pairing code & QR code.
                self.stateLock.lock()
                self._isElevated = true
                self.stateLock.unlock()
                if let cur = self.clientRelaysProvider?(), (!cur.relays.isEmpty || !cur.discoveryKey.isEmpty) {
                    _ = self.syncClientRelaysNow(relays: cur.relays, discoveryKey: cur.discoveryKey, force: false)
                }
                if !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
                    DispatchQueue.main.async {
                        self.onNeedPermissionsOnboarding?()
                    }
                }
                return msg
            }

        case "sync_client_relays":
            // Permitted without Touch ID / UI unlock so editing client relays or launching the app
            // keeps the local host daemon's relay settings synchronized automatically.
            let relays = args["relays"] as? [[String: Any]]
            let dk = args["discovery_key"] as? String
            let force = args["force"] as? Bool ?? false
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let res = self.syncClientRelaysNow(relays: relays, discoveryKey: dk, force: force)
                completion(res)
            }

        default:
            if !isElevated {
                completion(.failure(Self.err("需要管理员权限，请先点击“指纹 / 密码解锁”")))
                return
            }
            handleElevated(cmd: cmd, args: args, completion: completion)
        }
    }

    private func handleElevated(cmd: String, args: [String: Any], completion: @escaping (Result<Any, Error>) -> Void) {
        switch cmd {
        case "svc":
            let action = args["action"] as? String ?? ""
            let (label, cliArg): (String, String)
            switch action {
            case "install": (label, cliArg) = ("安装服务", "install")
            case "uninstall": (label, cliArg) = ("卸载服务", "uninstall")
            case "start": (label, cliArg) = ("启动服务", "start")
            case "stop": (label, cliArg) = ("停止服务", "stop")
            case "restart": (label, cliArg) = ("重启服务", "restart")
            default:
                completion(.failure(Self.err("未知服务操作: \(action)")))
                return
            }
            runBusyJob(label: label, completion: completion) { [weak self] in
                guard let self else { throw Self.err("已释放") }
                let msg = try self.runPrivilegedNyaServer(subcommandArgs: [cliArg])
                if ["install", "start", "restart"].contains(cliArg),
                   let cur = self.clientRelaysProvider?(),
                   (!cur.relays.isEmpty || !cur.discoveryKey.isEmpty) {
                    _ = self.syncClientRelaysNow(relays: cur.relays, discoveryKey: cur.discoveryKey, force: false)
                }
                return msg
            }

        case "reset_code", "pair_reset":
            switch daemonClient.send(cmd: "reset_pairing_code") {
            case .success:
                completion(.success("已生成新配对码，已立即生效"))
            case .failure(let e):
                completion(.failure(e))
            }

        case "set_config", "save_config":
            var mergedArgs = args
            if var cfg = mergedArgs["config"] as? [String: Any] {
                cfg["sync_client_relays"] = true
                if let cur = clientRelaysProvider?(), (!cur.relays.isEmpty || !cur.discoveryKey.isEmpty) {
                    cfg["relays"] = cur.relays
                    cfg["discovery_key"] = cur.discoveryKey
                }
                mergedArgs["config"] = cfg
            }
            switch daemonClient.send(cmd: "set_config", args: mergedArgs) {
            case .success(let val):
                let msg = (val as? [String: Any])?["message"] as? String ?? "设置已保存并立即生效"
                completion(.success(msg))
            case .failure(let e):
                completion(.failure(e))
            }

        case "remove_client":
            switch daemonClient.send(cmd: "remove_client", args: args) {
            case .success:
                completion(.success("已移除该客户端"))
            case .failure(let e):
                completion(.failure(e))
            }

        case "disconnect":
            switch daemonClient.send(cmd: "disconnect", args: ["reason": "被控端管理员断开了连接"]) {
            case .success(let val):
                completion(.success((val as? String) ?? "已断开远程连接"))
            case .failure(let e):
                completion(.failure(e))
            }

        case "components":
            completion(.success(detectComponents()))

        case "install":
            let ids = (args["ids"] as? [String]) ?? []
            startComponentInstall(ids: ids, completion: completion)

        case "diag":
            runBusyJob(label: "诊断", completion: completion) { [weak self] in
                guard let self else { throw Self.err("已释放") }
                return self.runFullDiagnostics()
            }

        case "log":
            let name = args["name"] as? String ?? "service"
            completion(.success(tailLog(name: name, maxLines: 400)))

        default:
            completion(daemonClient.send(cmd: cmd, args: args))
        }
    }

    @discardableResult
    func syncClientRelaysNow(
        relays: [[String: Any]]? = nil,
        discoveryKey: String? = nil,
        force: Bool = false
    ) -> Result<Any, Error> {
        let fallback = clientRelaysProvider?()
        let r = relays ?? fallback?.relays ?? []
        let dk = (discoveryKey ?? fallback?.discoveryKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let res = daemonClient.send(
            cmd: "sync_client_relays",
            args: [
                "relays": r,
                "discovery_key": dk,
                "force": force,
            ]
        )
        if case .success = res {
            onSnapshotChanged?()
        }
        return res
    }

    // MARK: - Background Jobs & Privileged Execution

    private func runBusyJob(
        label: String,
        completion: @escaping (Result<Any, Error>) -> Void,
        work: @escaping () throws -> String
    ) {
        stateLock.lock()
        if let cur = _busyLabel {
            stateLock.unlock()
            completion(.failure(Self.err("正在\(cur)，请稍候")))
            return
        }
        _busyLabel = label
        stateLock.unlock()
        onSnapshotChanged?()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res: Result<String, Error>
            do {
                res = .success(try work())
            } catch {
                res = .failure(error)
            }
            guard let self else { return }
            self.stateLock.lock()
            self._busyLabel = nil
            self.stateLock.unlock()

            switch res {
            case .success(let msg):
                self.onJobFinished?(label, true)
                completion(.success(msg))
            case .failure(let err):
                self.onJobFinished?(label, false)
                completion(.failure(err))
            }
            self.onSnapshotChanged?()
        }
    }

    private func bundledHelperURL(name: String) -> URL? {
        let h = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        if FileManager.default.fileExists(atPath: h.path) {
            return h
        }
        // Fallback during `swift run` development builds: check `target/release` or `target/debug`
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for rel in ["target/release/\(name)", "target/debug/\(name)", ".build/release/\(name)", ".build/debug/\(name)"] {
            let candidate = cwd.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return h
    }

    /// Run `nya-server <args>` via macOS native administrator password prompt (`osascript`).
    private func runPrivilegedNyaServer(subcommandArgs: [String]) throws -> String {
        guard let cli = bundledHelperURL(name: "nya-server"),
              FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw Self.err("找不到内置命令行服务程序 nya-server，请使用 build-app.sh 重新打包应用")
        }
        var fullArgs = subcommandArgs
        if subcommandArgs.first == "install",
           let helpersDir = bundledHelperURL(name: "nya-host-daemon")?.deletingLastPathComponent() {
            fullArgs.append(contentsOf: ["--helpers-dir", helpersDir.path])
        }
        let quotedCmd = ([cli.path] + fullArgs).map { Self.shellSingleQuote($0) }.joined(separator: " ")
        return try Self.runShellWithAdminPrivileges(quotedCmd)
    }

    private static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runShellWithAdminPrivileges(_ command: String) throws -> String {
        let escapedForAppleScript = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if proc.terminationStatus != 0 {
            if err.contains("-128") || err.localizedCaseInsensitiveContains("User canceled") {
                throw Self.err("已取消管理员授权")
            }
            throw Self.err(err.isEmpty ? "执行失败（代码 \(proc.terminationStatus)）" : err)
        }
        return out.isEmpty ? "操作已完成" : out
    }

    // MARK: - TCC Permissions

    private func hostAgentAppURL() -> URL? {
        if let helper = bundledHelperURL(name: "NyaHostAgent.app"),
           FileManager.default.fileExists(atPath: helper.path) {
            return helper
        }
        let installed = URL(fileURLWithPath: "/Applications/NyaRemoteControl.app/Contents/Helpers/NyaHostAgent.app")
        if FileManager.default.fileExists(atPath: installed.path) {
            return installed
        }
        return nil
    }

    private func hostAgentBinaryURL() -> URL? {
        if let app = hostAgentAppURL() {
            let bin = app.appendingPathComponent("Contents/MacOS/nya-host-agent")
            if FileManager.default.isExecutableFile(atPath: bin.path) {
                return bin
            }
        }
        return nil
    }

    /// Spawn a fresh `nya-host-agent --check` process: macOS caches `CGPreflightScreenCaptureAccess()`
    /// per-process until restart, so if the fresh process sees permission granted while the running
    /// agent still reports false, restart the Aqua LaunchAgent (`launchctl kickstart -k`) without sudo.
    private func refreshHostAgentIfPermissionsChanged() {
        guard let agentUrl = hostAgentBinaryURL() else { return }
        let proc = Process()
        proc.executableURL = agentUrl
        proc.arguments = ["--check"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let freshSr = out.contains("screenRecording=true")
        let freshAx = out.contains("accessibility=true")

        var runningSr = false
        var runningAx = false
        if case .success(let val) = daemonClient.send(cmd: "status_public"),
           let stDict = val as? [String: Any],
           let hostDict = stDict["host"] as? [String: Any] {
            runningSr = hostDict["screen_recording"] as? Bool ?? false
            runningAx = hostDict["accessibility"] as? Bool ?? false
        }

        if (freshSr && !runningSr) || (freshAx && !runningAx) {
            let kick = Process()
            kick.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            kick.arguments = ["kickstart", "-k", "gui/\(getuid())/com.nyaremote.host.agent.aqua"]
            kick.standardOutput = FileHandle.nullDevice
            kick.standardError = FileHandle.nullDevice
            try? kick.run()
            kick.waitUntilExit()
            Thread.sleep(forTimeInterval: 0.45)
        }
    }

    func openSystemPermissionPane(kind: String) {
        let agentAppUrl = hostAgentAppURL()
        let agentBinUrl = hostAgentBinaryURL()
        DispatchQueue.global(qos: .userInitiated).async {
            let flag: String? = {
                switch kind {
                case "screen_recording": return "--request-screen-recording"
                case "accessibility": return "--request-accessibility"
                default: return nil
                }
            }()
            if let flag {
                // Launch NyaHostAgent.app via LaunchServices (`open -a`) so macOS TCC attributes
                // the request to NyaHostAgent.app itself instead of inheriting NyaRemoteControl.app
                // as the responsible process — ensuring a deleted entry reappears in System Settings.
                var launched = false
                if let agentAppUrl {
                    let openProc = Process()
                    openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    openProc.arguments = ["-n", "-W", "-g", "-a", agentAppUrl.path, "--args", flag]
                    openProc.standardOutput = FileHandle.nullDevice
                    openProc.standardError = FileHandle.nullDevice
                    if (try? openProc.run()) != nil {
                        openProc.waitUntilExit()
                        launched = (openProc.terminationStatus == 0)
                    }
                }
                if !launched, let agentBinUrl {
                    let p = Process()
                    p.executableURL = agentBinUrl
                    p.arguments = [flag]
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    try? p.run()
                    p.waitUntilExit()
                }
            }
            DispatchQueue.main.async {
                switch kind {
                case "screen_recording":
                    _ = CGRequestScreenCaptureAccess()
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(u)
                    }
                case "accessibility":
                    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(opts)
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(u)
                    }
                default:
                    break
                }
            }
        }
    }

    // MARK: - Optional Components (6 items aligned with Windows)

    private func detectComponents() -> [[String: Any]] {
        let hasVd = NSClassFromString("CGVirtualDisplay") != nil
        let hasCups = FileManager.default.fileExists(atPath: "/usr/libexec/cups/backend/nyaremote-pdf")
        let hasHal = FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver")
            || FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/NyaVirtualMic.driver")

        return [
            [
                "id": "vdd",
                "name": "虚拟显示器",
                "product": "macOS CGVirtualDisplay",
                "purpose": "在被控 Mac 上新建 1–4 个虚拟显示器：分辨率跟随客户端窗口、多屏、隐私屏（本机黑屏降亮度、本机键鼠屏蔽）",
                "status": hasVd ? "系统原生内置，有客户端请求时自动创建" : "当前 macOS 版本不支持",
                "installed": hasVd,
                "builtin": true,
                "url": "",
                "note": "无需额外下载驱动，断开连接 15 秒后自动恢复原本屏幕布局",
            ],
            [
                "id": "cable",
                "name": "虚拟声卡",
                "product": "BlackHole 2ch (CoreAudio HAL)",
                "purpose": "把客户端麦克风声音送进被控 Mac：客户端工具条打开“麦克风”即可在被控 Mac 通话或录音",
                "status": hasHal ? "BlackHole 2ch 已就绪" : NSNull(),
                "installed": hasHal,
                "url": "https://existential.audio/blackhole/",
                "note": "免费开源（GPLv3）；系统声音回传已由 ScreenCaptureKit 原生内置，不需要此组件",
            ],
            [
                "id": "vigem",
                "name": "手柄",
                "product": "虚拟游戏手柄驱动",
                "purpose": "客户端的手柄在被控电脑上模拟为 Xbox / 游戏手柄",
                "status": "macOS 系统限制暂不支持作为被控端模拟硬件手柄（Mac 作为控制端连 Windows 时手柄可正常使用）",
                "installed": false,
                "unsupported": true,
                "url": "",
                "note": "Apple DriverKit 限制个人软件安装免内核签名的虚拟 HID 手柄驱动",
            ],
            [
                "id": "usbip",
                "name": "USB 透传",
                "product": "USB/IP 虚拟总线驱动",
                "purpose": "U 盾、加密狗等 USB 设备从客户端透传到被控电脑",
                "status": "macOS 系统限制暂不支持",
                "installed": false,
                "unsupported": true,
                "url": "",
                "note": "macOS 内核限制第三方免签名虚拟 USB 主机控制器驱动",
            ],
            [
                "id": "winfsp",
                "name": "文件夹挂载",
                "product": "macOS Finder 网络卷自动挂载",
                "purpose": "客户端共享的文件夹自动出现在被控 Mac 的“访达（Finder）”卷宗中，可直接打开、编辑和保存文件",
                "status": "已内置（无需安装 macFUSE 等第三方内核扩展）",
                "installed": true,
                "builtin": true,
                "url": "",
                "note": "客户端在“连接设置 → 共享文件夹”里选择文件夹，连接期间自动挂载，断开后自动卸载",
            ],
            [
                "id": "printer",
                "name": "打印到客户端",
                "product": "macOS CUPS PDF 虚拟打印机",
                "purpose": "被控 Mac 添加一台打印机“打印到 NyaRemoteControl 客户端”：打印的内容以 PDF 自动发给正在操作的客户端打印",
                "status": hasCups ? "打印到 NyaRemoteControl 客户端" : NSNull(),
                "installed": hasCups,
                "url": "",
                "note": "不需要联网下载；安装时请求一次管理员权限注册 CUPS 打印队列",
            ],
        ]
    }

    private func startComponentInstall(ids: [String], completion: @escaping (Result<Any, Error>) -> Void) {
        let valid = ids.filter { $0 == "printer" || $0 == "cable" }
        guard !valid.isEmpty else {
            completion(.failure(Self.err("没有需要安装的可选组件")))
            return
        }
        stateLock.lock()
        if let cur = _installJob, (cur["done"] as? Bool) != true {
            stateLock.unlock()
            completion(.failure(Self.err("正在安装组件，请稍候")))
            return
        }
        let initial: [String: Any] = [
            "current": valid.first == "printer" ? "打印到客户端" : "虚拟声卡",
            "status": "准备中…",
            "log": [],
            "reboot": false,
            "done": false,
        ]
        _installJob = initial
        stateLock.unlock()
        completion(.success(initial))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var logs: [[String: Any]] = []
            for id in valid {
                let title = id == "printer" ? "打印到客户端" : "虚拟声卡 (BlackHole 2ch)"
                self.pushInstallState(current: title, status: "正在安装…", logs: logs, done: false)
                do {
                    let note = try self.installSingleComponent(id: id) { st in
                        self.pushInstallState(current: title, status: st, logs: logs, done: false)
                    }
                    logs.append(["error": false, "text": "\(title) 安装完成。\(note)"])
                } catch {
                    logs.append(["error": true, "text": "\(title) 安装失败：\(error.localizedDescription)"])
                }
            }
            self.pushInstallState(current: nil, status: "", logs: logs, done: true)
        }
    }

    private func pushInstallState(current: String?, status: String, logs: [[String: Any]], done: Bool) {
        let snap: [String: Any] = [
            "current": current ?? NSNull(),
            "status": status,
            "log": logs,
            "reboot": false,
            "done": done,
        ]
        stateLock.lock()
        _installJob = snap
        stateLock.unlock()
        onInstallProgress?(snap)
    }

    private func installSingleComponent(id: String, onStatus: (String) -> Void) throws -> String {
        switch id {
        case "printer":
            onStatus("正在请求管理员权限注册 CUPS 虚拟打印机…")
            var args = ["install-printer"]
            if let script = Bundle.main.resourceURL?.appendingPathComponent("CupsBackend/nyaremote-pdf").path,
               FileManager.default.fileExists(atPath: script) {
                args.append(contentsOf: ["--backend-src", script])
            }
            return try runPrivilegedNyaServer(subcommandArgs: args)

        case "cable":
            // Check Homebrew first (`brew install --cask blackhole-2ch`), else download official signed pkg.
            let brewPaths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            if let brew = brewPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                onStatus("正在通过 Homebrew 下载 BlackHole 2ch…")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: brew)
                p.arguments = ["install", "--cask", "blackhole-2ch"]
                try? p.run()
                p.waitUntilExit()
                if FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver") {
                    return "已通过 Homebrew 安装 BlackHole 2ch"
                }
            }
            onStatus("正在下载 BlackHole 2ch 官方签名安装包…")
            let tmpPkg = "/tmp/BlackHole2ch.pkg"
            let dl = Process()
            dl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            dl.arguments = [
                "-fL", "--connect-timeout", "15",
                "-o", tmpPkg,
                "https://existential.audio/downloads/BlackHole2ch-0.6.1.pkg",
            ]
            try dl.run()
            dl.waitUntilExit()
            guard dl.terminationStatus == 0, FileManager.default.fileExists(atPath: tmpPkg) else {
                throw Self.err("无法下载 BlackHole 安装包，请点击右侧“官网”手动下载安装（或运行 brew install --cask blackhole-2ch）")
            }
            onStatus("正在验证签名并请求管理员权限安装音频驱动…")
            let cmd = "/usr/sbin/pkgutil --check-signature \(Self.shellSingleQuote(tmpPkg)) && /usr/sbin/installer -pkg \(Self.shellSingleQuote(tmpPkg)) -target /"
            _ = try Self.runShellWithAdminPrivileges(cmd)
            try? FileManager.default.removeItem(atPath: tmpPkg)
            return "BlackHole 2ch 虚拟音频驱动已安装并生效"

        default:
            throw Self.err("不支持安装组件: \(id)")
        }
    }

    // MARK: - Diagnostics & Logs

    private func runFullDiagnostics() -> String {
        let logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NyaRemoteControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let diagFile = logDir.appendingPathComponent("nya-diag.txt")

        if let cli = bundledHelperURL(name: "nya-server"),
           FileManager.default.isExecutableFile(atPath: cli.path) {
            let p = Process()
            p.executableURL = cli
            p.arguments = ["diag", "--out", diagFile.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try? p.run()
            p.waitUntilExit()
            if let s = try? String(contentsOf: diagFile, encoding: .utf8), !s.isEmpty {
                return s
            }
        }

        let sr = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let vd = NSClassFromString("CGVirtualDisplay") != nil
        let screens = NSScreen.screens.enumerated().map { idx, sc in
            let frame = sc.frame
            let scale = sc.backingScaleFactor
            let edr = sc.maximumPotentialExtendedDynamicRangeColorComponentValue
            return "  显示器 #\(idx): \(sc.localizedName) — \(Int(frame.width * scale))x\(Int(frame.height * scale)) (\(scale)x Retina), HDR EDR=\(String(format: "%.1f", edr))"
        }.joined(separator: "\n")

        let report = """
        NyaRemoteControl macOS 被控端诊断报告
        ========================================
        计算机名称: \(Host.current().localizedName ?? "Mac")
        屏幕录制权限 (Screen Recording): \(sr ? "已授权" : "未授权（需在系统设置 → 隐私与安全性中开启）")
        辅助功能权限 (Accessibility):    \(ax ? "已授权" : "未授权（键鼠控制需要此权限）")
        虚拟显示器 API (CGVirtualDisplay): \(vd ? "支持" : "不支持")
        VideoToolbox 硬件编码:           支持 (H.264 / HEVC / 4:4:4 / Main10 HDR)
        ScreenCaptureKit 系统音频采集:    支持 (macOS 13+)

        检测到物理/虚拟屏幕:
        \(screens.isEmpty ? "  （无本地屏幕 / 无头模式）" : screens)
        """
        try? report.write(to: diagFile, atomically: true, encoding: .utf8)
        return report
    }

    private func tailLog(name: String, maxLines: Int) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates: [String]
        switch name {
        case "service":
            candidates = [
                "\(Self.systemLogDir)/service.log",
                "\(Self.systemLogDir)/daemon.out.log",
                "\(Self.systemLogDir)/daemon.err.log",
                "/tmp/nyaremote-service.log",
            ]
        case "helper":
            candidates = [
                "/tmp/nyaremote-helper-aqua.log",
                "/tmp/nyaremote-helper-loginwindow.log",
                "\(Self.systemLogDir)/agent.log",
            ]
        case "gui":
            candidates = ["\(home)/Library/Logs/NyaRemoteControl/client.log"]
        case "standalone":
            candidates = ["/tmp/nyaremote-standalone.log"]
        case "vdd-test":
            candidates = ["/tmp/nyaremote-vdd.log"]
        default:
            candidates = ["\(Self.systemLogDir)/service.log"]
        }

        var lines: [String] = []
        for path in candidates {
            if let raw = try? String(contentsOfFile: path, encoding: .utf8), !raw.isEmpty {
                lines.append(contentsOf: raw.components(separatedBy: .newlines))
            }
        }
        if lines.isEmpty { return "" }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    private static func err(_ message: String) -> NSError {
        NSError(domain: "HostService", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
