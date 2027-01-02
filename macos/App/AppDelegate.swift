import AppKit
import CNyaMacCore
import NyaMacCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appClient: NyaAppClient!
    private var launcher: WebUiWindowController!
    private var tray: TrayController!
    private let hostDaemon = HostDaemonClient()
    private lazy var hostService = HostServiceManager(daemonClient: hostDaemon)
    private let gamepad = GamepadManager()

    private var sessions: [UUID: RemoteSessionController] = [:]
    private var sessionOrder: [UUID] = []
    private var pendingSessionId: UUID?
    private var lastPendingAddress: String = ""
    private var lastPendingTitle: String = ""
    private var focusedSessionId: UUID?
    private var tabbedSessions: Bool = false

    private var dataDir: String!
    private var pendingInviteLink: String?
    private var hostPollTimer: Timer?
    private var lastPushedHostSnapJson: String = ""
    private var appStopping: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleExternalReopen),
            name: reopenNotificationName,
            object: nil
        )

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dirUrl = appSupport.appendingPathComponent("NyaRemoteControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dirUrl, withIntermediateDirectories: true)
        self.dataDir = dirUrl.path

        let caps = VideoToolboxDecoder.probeCapabilities()
        ClientLogger.log("[App] Launching NyaRemoteControl macOS, decode=\(caps.summary)")
        self.appClient = NyaAppClient(dataDir: dataDir, decodeSummary: caps.summary)

        let webRoot = resolveWebRoot()
        self.launcher = WebUiWindowController(appClient: appClient, webRoot: webRoot)
        startAppEventLoop()

        self.hostService.clientRelaysProvider = { [weak self] in
            self?.currentClientRelays() ?? ([], "")
        }

        // Sync initial close_to_tray, tabbed_sessions, check_updates & local host relays from client.toml
        let initRaw = appClient.call(cmd: "state", argsJson: "null")
        if let sd = initRaw.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let st = root["data"] as? [String: Any] {
            self.launcher.closeToTray = st["close_to_tray"] as? Bool ?? true
            self.tabbedSessions = st["tabbed_sessions"] as? Bool ?? false
            if st["check_updates"] as? Bool ?? true {
                _ = appClient.call(cmd: "update_check", argsJson: #"{"silent":true}"#)
            }
            let initRelays = st["relays"] as? [[String: Any]] ?? []
            let initDkey = (st["discovery_key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !initRelays.isEmpty || !initDkey.isEmpty {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    _ = self?.hostService.syncClientRelaysNow(relays: initRelays, discoveryKey: initDkey, force: false)
                }
            }
        }

        self.launcher.onConnectRequest = { [weak self] addr, name in
            self?.startOrFocusSession(address: addr, name: name)
        }
        self.launcher.onFocusHost = { [weak self] query in
            self?.focusSession(matching: query)
        }
        self.launcher.onDisconnectHost = { [weak self] query in
            self?.disconnectSession(matching: query)
        }
        self.launcher.onTabbedSessionsChanged = { [weak self] on in
            self?.applyTabbedSessionsMode(on)
        }
        self.launcher.onCancelConnect = { [weak self] in
            guard let self else { return }
            if let pid = self.pendingSessionId {
                self.stopSession(id: pid)
            }
            self.launcher.emit(event: "connect", payload: ["phase": "idle"])
        }
        self.launcher.onSubmitPairingCode = { [weak self] code in
            guard let self else { return }
            let target = self.pendingSessionId.flatMap { self.sessions[$0] }
            target?.session.submitPairingCode(code ?? "")
            if code == nil || code!.isEmpty {
                if let pid = self.pendingSessionId {
                    self.stopSession(id: pid)
                }
                self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            } else {
                self.launcher.emit(event: "connect", payload: ["phase": "connecting", "label": target?.title ?? self.lastPendingTitle])
            }
        }
        self.launcher.onAcceptFingerprint = { [weak self] ok in
            guard let self else { return }
            let target = self.pendingSessionId.flatMap { self.sessions[$0] }
            target?.session.acceptFingerprint(ok)
            if ok {
                self.launcher.emit(event: "connect", payload: ["phase": "connecting", "label": target?.title ?? self.lastPendingTitle])
            } else {
                if let pid = self.pendingSessionId {
                    self.stopSession(id: pid)
                }
                self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            }
        }
        self.launcher.onInviteConfirm = { [weak self] ok in
            guard let self else { return }
            let link = self.pendingInviteLink
            self.pendingInviteLink = nil
            self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            if ok, let link {
                self.startOrFocusSession(address: link, name: nil)
            }
        }
        self.launcher.onPinChangedRetry = { [weak self] retry in
            guard let self else { return }
            let addr = self.lastPendingAddress
            let title = self.lastPendingTitle
            if let pid = self.pendingSessionId {
                self.stopSession(id: pid)
            }
            self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            if retry, !addr.isEmpty {
                let clearReq = "{\"address\":\"\(addr)\"}"
                let rawState = self.appClient.call(cmd: "clear_fingerprint", argsJson: clearReq)
                if let sd = rawState.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
                   let stateObj = parsed["data"] {
                    self.launcher.emit(event: "state", payload: stateObj)
                }
                self.startOrFocusSession(address: addr, name: title.isEmpty ? nil : title)
            }
        }

        self.hostService.onSnapshotChanged = { [weak self] in
            self?.pushHostSnapshotIfChanged(force: true)
        }
        self.hostService.onJobFinished = { [weak self] label, ok in
            self?.launcher.emit(event: "host.job", payload: ["label": label, "ok": ok])
        }
        self.hostService.onInstallProgress = { [weak self] progress in
            self?.launcher.emit(event: "host.install", payload: progress)
        }
        self.hostService.onNeedPermissionsOnboarding = { [weak self] in
            self?.presentPermissionsOnboardingWizard()
        }

        self.launcher.onWindowHiddenOrClosed = { [weak self] in
            // Auto-lock pairing code & host settings whenever the main window is closed/hidden to menu bar.
            self?.hostService.lock()
        }
        self.launcher.onElevateRequest = { [weak self] done in
            guard let self else { return }
            self.hostService.unlockWithBiometricsOrPassword(completion: done)
        }
        self.launcher.onHostCommand = { [weak self] cmd, args, done in
            guard let self else { return }
            self.hostService.handle(cmd: cmd, args: args) { [weak self] res in
                done(res)
                if cmd != "snapshot" {
                    self?.pushHostSnapshotIfChanged(force: true)
                }
            }
        }
        self.launcher.showWindow(nil)

        self.hostPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.launcher.window?.isVisible == true else { return }
            DispatchQueue.global(qos: .utility).async {
                self.pushHostSnapshotIfChanged(force: false)
            }
        }

        self.tray = TrayController(
            onShowLauncher: { [weak self] in
                self?.showLauncherWindow()
            },
            sessionsProvider: { [weak self] in
                self?.buildTraySessionEntries() ?? []
            },
            onFocusSession: { [weak self] id, slot in
                self?.sessions[id]?.focusWindow(slot: slot)
            },
            onDisconnectSession: { [weak self] id in
                self?.stopSession(id: id)
            },
            onDisconnectAll: { [weak self] in
                self?.stopAllSessions()
            },
            onMergeTabs: { [weak self] in
                self?.mergeAllRemoteWindowsToTabs()
            },
            onQuit: { [weak self] in
                self?.appStopping = true
                self?.stopAllSessions()
                self?.hostService.lock()
                self?.launcher.closeToTray = false
                NSApp.terminate(nil)
            }
        )
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showLauncherWindow()
        }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        return tray?.buildDockMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self, name: reopenNotificationName, object: nil)
        appStopping = true
        stopAllSessions()
    }

    @objc private func handleExternalReopen() {
        DispatchQueue.main.async { [weak self] in
            self?.showLauncherWindow()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "nyaremote" {
            if let invJson = NyaAppClient.parseInvite(url.absoluteString),
               let data = invJson.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                pendingInviteLink = url.absoluteString
                showLauncherWindow()
                launcher.emit(event: "connect", payload: [
                    "phase": "invite",
                    "label": obj["name"] as? String ?? "远程电脑",
                    "addresses": obj["addresses"] as? [String] ?? [],
                ])
            }
        }
    }

    @objc private func showLauncherWindow() {
        if let win = launcher.window, win.isMiniaturized {
            win.deminiaturize(nil)
        }
        launcher.showWindow(nil)
        launcher.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func currentClientRelays() -> (relays: [[String: Any]], discoveryKey: String) {
        let raw = appClient.call(cmd: "state", argsJson: "null")
        guard let sd = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
              let st = root["data"] as? [String: Any] else {
            return ([], "")
        }
        let relays = st["relays"] as? [[String: Any]] ?? []
        let dk = (st["discovery_key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (relays, dk)
    }

    private func pushHostSnapshotIfChanged(force: Bool) {
        let snap = hostService.buildSnapshot()
        if let data = try? JSONSerialization.data(withJSONObject: snap, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            if !force && json == lastPushedHostSnapJson {
                return
            }
            lastPushedHostSnapJson = json
        }
        launcher.emit(event: "host.snapshot", payload: snap)
    }

    private func presentPermissionsOnboardingWizard() {
        NSApp.activate(ignoringOtherApps: true)
        if !CGPreflightScreenCaptureAccess() {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "第 1 步（共 2 步）：开启“屏幕录制”权限"
            alert.informativeText = "为了让远程电脑看到这台 Mac 的画面和听到系统声音，请在接下来的“系统设置 → 隐私与安全性 → 屏幕录制”中打开 NyaRemoteControl（及 NyaHostAgent）的开关。"
            alert.addButton(withTitle: "打开“屏幕录制”设置")
            alert.addButton(withTitle: "稍后开启")
            if alert.runModal() == .alertFirstButtonReturn {
                hostService.openSystemPermissionPane(kind: "screen_recording")
            }
        }
        if !AXIsProcessTrusted() {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "第 2 步（共 2 步）：开启“辅助功能（控制键鼠）”权限"
            alert.informativeText = "为了让远程电脑操作这台 Mac 的鼠标和键盘，请在“系统设置 → 隐私与安全性 → 辅助功能”中打开 NyaRemoteControl（及 NyaHostAgent）的开关。"
            alert.addButton(withTitle: "打开“辅助功能”设置")
            alert.addButton(withTitle: "完成")
            if alert.runModal() == .alertFirstButtonReturn {
                hostService.openSystemPermissionPane(kind: "accessibility")
            }
        }
        pushHostSnapshotIfChanged(force: true)
    }

    private func resolveWebRoot() -> URL {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: res.appendingPathComponent("client.html").path) {
            return res
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return cwd.appendingPathComponent("../common/web/dist").standardizedFileURL
    }

    // MARK: - Multi-Session Management

    private func orderedSessions() -> [RemoteSessionController] {
        sessionOrder.compactMap { sessions[$0] }
    }

    private func connectedSessions() -> [RemoteSessionController] {
        orderedSessions().filter { $0.isConnected }
    }

    private func allRemoteWindows() -> [NSWindow] {
        orderedSessions().flatMap { ctrl in
            ctrl.displayWindows.keys.sorted().compactMap { ctrl.displayWindows[$0]?.window }
        }
    }

    private func visibleRemoteWindows() -> [NSWindow] {
        allRemoteWindows().filter { $0.isVisible }
    }

    private func buildTraySessionEntries() -> [TraySessionMenuEntry] {
        connectedSessions().map { ctrl in
            TraySessionMenuEntry(
                id: ctrl.id,
                title: ctrl.title,
                pathShort: ctrl.activePathShort,
                displaySlots: ctrl.sortedDisplaySlots(),
                isActive: ctrl.hasKeyWindow() || focusedSessionId == ctrl.id
            )
        }
    }

    private func focusSession(matching query: String) {
        if let found = orderedSessions().first(where: { $0.isConnected && $0.matches(query: query) }) {
            found.focusWindow()
        }
    }

    private func disconnectSession(matching query: String) {
        if let found = orderedSessions().first(where: { $0.matches(query: query) }) {
            stopSession(id: found.id)
        }
    }

    private func activateSessionFocus(_ id: UUID) {
        guard let target = sessions[id] else { return }
        focusedSessionId = id
        for (_, s) in sessions {
            s.setClipboardActive(s.id == id)
        }
        gamepad.start()
        gamepad.setTargetSession(target.session)
    }

    private func syncActiveSessionsToWeb() {
        let entries: [[String: Any]] = connectedSessions().map { ctrl in
            [
                "id": ctrl.id.uuidString,
                "name": ctrl.title,
                "address": ctrl.canonicalAddress.isEmpty ? ctrl.targetAddress : ctrl.canonicalAddress,
                "fingerprint": ctrl.fingerprint,
                "path_short": ctrl.activePathShort,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["sessions": entries]),
              let json = String(data: data, encoding: .utf8) else { return }
        let rawState = appClient.call(cmd: "set_active_sessions", argsJson: json)
        if let sd = rawState.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let stateObj = parsed["data"] {
            launcher.emit(event: "state", payload: stateObj)
        }
    }

    private func applyTabbedSessionsMode(_ on: Bool) {
        tabbedSessions = on
        if on {
            for w in allRemoteWindows() {
                w.tabbingMode = .preferred
            }
            mergeAllRemoteWindowsToTabs()
        } else {
            separateAllTabbedRemoteWindows()
        }
    }

    @objc private func mergeAllRemoteWindowsToTabs() {
        let candidates = visibleRemoteWindows().filter { !$0.styleMask.contains(.fullScreen) }
        guard candidates.count >= 2 else { return }
        let anchor = candidates.first(where: { $0.isKeyWindow }) ?? candidates[0]
        for w in candidates where w !== anchor {
            if w.tabGroup !== anchor.tabGroup {
                anchor.addTabbedWindow(w, ordered: .above)
            }
        }
        anchor.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func separateAllTabbedRemoteWindows() {
        let wins = allRemoteWindows()
        for w in wins {
            w.tabbingMode = .automatic
        }
        for w in wins where w.isVisible && !w.styleMask.contains(.fullScreen) {
            if (w.tabbedWindows?.count ?? 0) > 1 {
                w.moveTabToNewWindow(nil)
            }
        }
    }

    private func startOrFocusSession(address: String, name: String?) {
        var targetAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetAddr.isEmpty else { return }

        var targetAddrs: [String] = []
        var pairingCode = ""
        var fingerprint = ""
        var displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let invJson = NyaAppClient.parseInvite(targetAddr),
           let data = invJson.data(using: .utf8),
           let inv = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            targetAddrs = inv["addresses"] as? [String] ?? []
            targetAddr = targetAddrs.first ?? targetAddr
            pairingCode = inv["code"] as? String ?? ""
            fingerprint = inv["fingerprint"] as? String ?? ""
            if displayName.isEmpty, let invName = inv["name"] as? String, !invName.isEmpty {
                displayName = invName
            }
        }

        var canonicalAddr = targetAddr
        var swapCmdCtrl = false
        var wantHdrSetting = true
        var settingsDict: [String: Any] = [:]
        var clientName = Host.current().localizedName ?? "Mac"
        var lastDirectAddr = ""
        var relaysVal: [[String: Any]] = []

        if let reqData = try? JSONSerialization.data(withJSONObject: [
            "address": targetAddr,
            "fingerprint": fingerprint,
        ]),
           let reqJson = String(data: reqData, encoding: .utf8) {
            let effRaw = appClient.call(cmd: "effective_settings", argsJson: reqJson)
            if let d = effRaw.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let data = root["data"] as? [String: Any] {
                if let cAddr = data["canonical_address"] as? String, !cAddr.isEmpty {
                    canonicalAddr = cAddr
                }
                if displayName.isEmpty, let hName = data["host_name"] as? String, !hName.isEmpty {
                    displayName = hName
                }
                if fingerprint.isEmpty {
                    fingerprint = data["fingerprint"] as? String ?? ""
                }
                if let ts = data["tabbed_sessions"] as? Bool {
                    self.tabbedSessions = ts
                }
                clientName = data["client_name"] as? String ?? clientName
                lastDirectAddr = data["last_direct_addr"] as? String ?? ""
                relaysVal = data["relays"] as? [[String: Any]] ?? []
                if let settings = data["settings"] as? [String: Any] {
                    settingsDict = settings
                    swapCmdCtrl = settings["swap_cmd_ctrl"] as? Bool ?? false
                    wantHdrSetting = settings["hdr"] as? Bool ?? true
                }
            }
        }

        if displayName.isEmpty {
            displayName = targetAddr
        }

        // If already connected to this exact host, bring its window/tab to front instead of reconnecting!
        if let existing = connectedSessions().first(where: {
            $0.matches(query: targetAddr, canonicalQuery: canonicalAddr, queryFingerprint: fingerprint)
        }) {
            launcher.emit(event: "connect", payload: ["phase": "idle"])
            existing.focusWindow()
            return
        }

        // Cancel any unfinished connection attempt in progress (leaving established sessions untouched).
        if let pid = pendingSessionId, let pendingCtrl = sessions[pid], !pendingCtrl.isConnected {
            stopSession(id: pid)
        }

        let caps = VideoToolboxDecoder.probeCapabilities()
        let availableRelays = relaysVal.compactMap { item -> String? in
            let enabled = item["enabled"] as? Bool ?? true
            let srv = (item["server"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tok = (item["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (enabled && !srv.isEmpty && !tok.isEmpty) ? srv : nil
        }

        // Only request HDR10 passthrough on true reference HDR/XDR displays.
        let mainScreen = NSScreen.main ?? NSScreen.screens.first
        let screenSupportsHdr = (mainScreen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        let enableHdr = wantHdrSetting && screenSupportsHdr
        let hwDecode = settingsDict["hw_decode"] as? Bool ?? true
        let rawMaxFps = settingsDict["max_fps"] as? Int ?? 0
        let screenHz = mainScreen?.maximumFramesPerSecond ?? 60
        let effectiveMaxFps = rawMaxFps > 0 ? rawMaxFps : max(60, screenHz)

        let screenMetrics = RemoteSessionController.screenBackingMetrics(for: mainScreen)
        let vdSizeMode = settingsDict["vd_size"] as? String ?? "window"
        let vdScaleOn = settingsDict["vd_scale"] as? Bool ?? true
        let wantFullscreen = settingsDict["fullscreen"] as? Bool ?? false
        let initialVdDims: (UInt32, UInt32)
        switch vdSizeMode {
        case "fixed":
            initialVdDims = RemoteSessionController.clampVirtualDims(
                settingsDict["vd_width"] as? Int ?? 1920,
                settingsDict["vd_height"] as? Int ?? 1080
            )
        case "screen":
            initialVdDims = (screenMetrics.width, screenMetrics.height)
        default: // "window"
            if wantFullscreen {
                initialVdDims = (screenMetrics.width, screenMetrics.height)
            } else {
                let backingScale = mainScreen?.backingScaleFactor ?? 2.0
                initialVdDims = RemoteSessionController.clampVirtualDims(
                    Int((1280.0 * backingScale).rounded()),
                    Int((760.0 * backingScale).rounded())
                )
            }
        }
        let initialVdScalePercent: Int = vdScaleOn ? Int(screenMetrics.scalePercent) : 0

        let cfgObj: [String: Any] = [
            "address": targetAddr,
            "addresses": targetAddrs,
            "client_name": clientName,
            "fingerprint": fingerprint,
            "pairing_code": pairingCode,
            "mode": settingsDict["mode"] as? String ?? "office",
            "display": settingsDict["display"] as? Int ?? 0,
            "bitrate_kbps": settingsDict["bitrate_kbps"] as? Int ?? 0,
            "unlimited_bitrate": settingsDict["unlimited_bitrate"] as? Bool ?? false,
            "bitrate_policy": settingsDict["bitrate_policy"] as? String ?? "auto",
            "max_fps": effectiveMaxFps,
            "encoder": settingsDict["encoder"] as? String ?? "auto",
            "codec": settingsDict["codec"] as? String ?? "auto",
            "chroma": settingsDict["chroma"] as? String ?? "auto",
            "audio": settingsDict["audio"] as? Bool ?? true,
            "clipboard": settingsDict["clipboard"] as? Bool ?? true,
            "multi_window": settingsDict["multi_window"] as? Bool ?? false,
            "vd_count": settingsDict["vd_count"] as? Int ?? 0,
            "physical_off": settingsDict["physical_off"] as? Bool ?? false,
            "block_input": settingsDict["block_input"] as? Bool ?? false,
            "vd_width": Int(initialVdDims.0),
            "vd_height": Int(initialVdDims.1),
            "vd_scale_percent": initialVdScalePercent,
            "transport": settingsDict["transport"] as? String ?? "auto",
            "route_mode": settingsDict["route_mode"] as? String ?? "auto",
            "preferred_relay": settingsDict["preferred_relay"] as? String ?? "",
            "last_direct_addr": lastDirectAddr,
            "relays": relaysVal,
            "video_transport": settingsDict["video_transport"] as? String ?? "auto",
            "shared_folders": settingsDict["shared_folders"] as? [[String: Any]] ?? [],
            "hdr": enableHdr,
            "has_hevc": caps.hevc,
            "has_av1": caps.av1 && hwDecode,
            "has_444": caps.yuv444,
            "has_10bit": caps.tenBit && enableHdr,
        ]
        guard let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
              let cfgJson = String(data: cfgData, encoding: .utf8) else { return }

        self.lastPendingAddress = targetAddr
        self.lastPendingTitle = displayName
        launcher.emit(event: "connect", payload: ["phase": "connecting", "label": displayName])

        do {
            let controller = try RemoteSessionController(
                dataDir: dataDir,
                appClient: appClient,
                targetAddress: targetAddr,
                canonicalAddress: canonicalAddr,
                fingerprint: fingerprint,
                displayName: displayName,
                configJson: cfgJson,
                settingsDict: settingsDict,
                swapCmdCtrl: swapCmdCtrl,
                availableRelays: availableRelays
            )
            let cid = controller.id
            self.sessions[cid] = controller
            self.sessionOrder.append(cid)
            self.pendingSessionId = cid

            controller.preferTabbingProvider = { [weak self] in
                self?.tabbedSessions ?? false
            }
            controller.useFrameAutosaveProvider = { [weak self] in
                self?.visibleRemoteWindows().isEmpty ?? true
            }
            controller.onPhaseEvent = { [weak self] payload in
                guard let self else { return }
                if (payload["phase"] as? String) == "idle", self.pendingSessionId == cid {
                    self.pendingSessionId = nil
                }
                self.launcher.emit(event: "connect", payload: payload)
            }
            controller.onNotice = { [weak self] kind, text in
                self?.launcher.emit(event: "notice", payload: ["kind": kind, "text": text])
            }
            controller.onStateUpdated = { [weak self] stateObj in
                self?.launcher.emit(event: "state", payload: stateObj)
            }
            controller.onConnectedChanged = { [weak self] in
                self?.syncActiveSessionsToWeb()
            }
            controller.onShowLauncher = { [weak self] in
                self?.showLauncherWindow()
            }
            controller.peerSessionsProvider = { [weak self] in
                guard let self else { return [] }
                return self.connectedSessions().map { s in
                    (id: s.id, title: s.title, isCurrent: s.id == cid)
                }
            }
            controller.onFocusPeerSession = { [weak self] peerId in
                self?.sessions[peerId]?.focusWindow()
            }
            controller.onMergeAllTabs = { [weak self] in
                self?.mergeAllRemoteWindowsToTabs()
            }
            controller.onSessionFocused = { [weak self] focusedId in
                self?.activateSessionFocus(focusedId)
            }
            controller.onMicWillEnable = { [weak self] activeMicId in
                guard let self else { return }
                for (id, other) in self.sessions where id != activeMicId {
                    other.disableMicrophone()
                }
            }
            controller.onGamepadRumble = { [weak self] sess, idx, large, small in
                self?.gamepad.rumble(for: sess, index: idx, largeMotor: large, smallMotor: small)
            }
            controller.onWindowOpened = { [weak self, weak controller] winCtrl, slot in
                guard let self, let controller else { return }
                let existingWins = self.visibleRemoteWindows()
                var mergedIntoTabGroup = false
                if let newWin = winCtrl.window {
                    if self.tabbedSessions && slot == 0,
                       let anchor = existingWins.first(where: { $0 !== newWin && !$0.styleMask.contains(.fullScreen) }) {
                        winCtrl.showWindow(nil)
                        if newWin.tabGroup !== anchor.tabGroup {
                            anchor.addTabbedWindow(newWin, ordered: .above)
                        }
                        newWin.makeKeyAndOrderFront(nil)
                        mergedIntoTabGroup = true
                    } else {
                        if (!controller.initialFullscreen || slot != 0),
                           let anchor = existingWins.last(where: { $0 !== newWin && !$0.styleMask.contains(.fullScreen) }) {
                            let topLeft = NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)
                            _ = newWin.cascadeTopLeft(from: topLeft)
                        }
                        winCtrl.showWindow(nil)
                        newWin.makeKeyAndOrderFront(nil)
                    }
                    if slot == 0 && controller.consumeInitialFullscreen() && !mergedIntoTabGroup {
                        DispatchQueue.main.async {
                            if !newWin.styleMask.contains(.fullScreen) {
                                newWin.toggleFullScreen(nil)
                            }
                        }
                    }
                } else {
                    winCtrl.showWindow(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
                self.activateSessionFocus(controller.id)
            }
            controller.onSessionEnded = { [weak self] endedId in
                self?.handleSessionEnded(id: endedId)
            }

            controller.start()
        } catch {
            launcher.emit(event: "connect", payload: ["phase": "idle"])
            launcher.emit(event: "notice", payload: ["kind": "error", "text": error.localizedDescription])
        }
    }

    private func stopSession(id: UUID) {
        guard let ctrl = sessions.removeValue(forKey: id) else { return }
        sessionOrder.removeAll { $0 == id }
        if pendingSessionId == id {
            pendingSessionId = nil
        }
        ctrl.stop(notifyCoordinator: false)
        reconcileAfterSessionRemoved(removedId: id)
    }

    private func handleSessionEnded(id: UUID) {
        sessions.removeValue(forKey: id)
        sessionOrder.removeAll { $0 == id }
        if pendingSessionId == id {
            pendingSessionId = nil
        }
        reconcileAfterSessionRemoved(removedId: id)
    }

    private func reconcileAfterSessionRemoved(removedId: UUID) {
        if sessions.isEmpty {
            focusedSessionId = nil
            gamepad.setTargetSession(nil)
            gamepad.stop()
        } else if focusedSessionId == removedId {
            if let next = orderedSessions().first(where: { $0.hasKeyWindow() }) ?? orderedSessions().last {
                activateSessionFocus(next.id)
            }
        }
        if !appStopping {
            syncActiveSessionsToWeb()
        }
    }

    private func stopAllSessions() {
        pendingSessionId = nil
        let all = orderedSessions()
        sessions.removeAll()
        sessionOrder.removeAll()
        focusedSessionId = nil
        gamepad.setTargetSession(nil)
        gamepad.stop()
        for ctrl in all {
            ctrl.stop(notifyCoordinator: false)
        }
        if !appStopping {
            syncActiveSessionsToWeb()
        }
    }

    // MARK: - App Event Loop & Menu Bar

    private func startAppEventLoop() {
        guard let client = self.appClient else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while self?.appStopping == false {
                guard let raw = client.pollEvent(timeoutMs: 300),
                      let data = raw.data(using: .utf8),
                      let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let kind = ev["kind"] as? String else {
                    continue
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    switch kind {
                    case "state":
                        if let stateObj = ev["data"] {
                            self.launcher.emit(event: "state", payload: stateObj)
                        }
                    case "notice":
                        let level = ev["level"] as? String ?? "info"
                        let text = ev["text"] as? String ?? ""
                        if !text.isEmpty {
                            self.launcher.emit(event: "notice", payload: ["kind": level, "text": text])
                        }
                    case "open_url":
                        if let s = ev["url"] as? String, let u = URL(string: s) {
                            NSWorkspace.shared.open(u)
                        }
                    case "quit_for_update":
                        ClientLogger.log("[Update] Quitting application for silent background update...")
                        if let sf = ev["status_file"] as? String, !sf.isEmpty {
                            let fromVer = ev["from"] as? String ?? ""
                            let toVer = ev["to"] as? String ?? ""
                            launchDetachedUpdateHud(statusFile: sf, from: fromVer, to: toVer)
                        }
                        self.appStopping = true
                        self.stopAllSessions()
                        self.hostService.lock()
                        self.launcher.closeToTray = false
                        NSApp.terminate(nil)
                    default:
                        break
                    }
                }
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "NyaRemoteControl")
        let showMainAppItem = NSMenuItem(title: "打开主界面", action: #selector(showLauncherWindow), keyEquivalent: "0")
        showMainAppItem.target = self
        appMenu.addItem(showMainAppItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 NyaRemoteControl", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 NyaRemoteControl", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (required for Cmd+C/V/X/A/Z in WKWebView & NSTextField)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu (bound to NSApp.windowsMenu so macOS auto-populates all open windows & native tab items)
        let winMenuItem = NSMenuItem()
        let winMenu = NSMenu(title: "窗口")
        let homeWinItem = NSMenuItem(title: "主界面 (NyaRemoteControl)", action: #selector(showLauncherWindow), keyEquivalent: "0")
        homeWinItem.target = self
        winMenu.addItem(homeWinItem)
        winMenu.addItem(.separator())
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winMenu.addItem(.separator())
        let mergeTabsItem = NSMenuItem(title: "合并所有远程窗口为标签页", action: #selector(mergeAllRemoteWindowsToTabs), keyEquivalent: "")
        mergeTabsItem.target = self
        winMenu.addItem(mergeTabsItem)
        winMenu.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        winMenuItem.submenu = winMenu
        mainMenu.addItem(winMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = winMenu
    }
}
