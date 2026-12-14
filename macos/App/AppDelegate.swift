import AppKit
import CNyaMacCore
import NyaMacCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appClient: NyaAppClient!
    private var launcher: WebUiWindowController!
    private var tray: TrayController!
    private let hostDaemon = HostDaemonClient()
    private lazy var hostService = HostServiceManager(daemonClient: hostDaemon)

    private var activeSession: NyaSessionClient?
    private var displayWindows: [UInt32: RemoteDisplayWindowController] = [:]
    private var decoders: [UInt32: VideoToolboxDecoder] = [:]
    private var audioEngine: AudioEngine?
    private var clipboard: ClipboardBridge?
    private var gamepad: GamepadManager?
    private var dataDir: String!
    private var pendingInviteLink: String?
    private var currentSessionTitle: String = ""
    private var currentSessionAddress: String = ""
    private var currentHostSettings: [String: Any] = [:]
    private var currentSwapCmdCtrl: Bool = false
    private var currentPrintMode: String = "print"
    private var currentMode: String = "office"
    private var currentBitratePolicy: String = "auto"
    private var currentTransportPref: String = "auto"
    private var currentActiveTransport: String = "udp"
    private var currentRouteMode: String = "auto"
    private var currentPreferredRelay: String = ""
    private var currentAvailableRelays: [String] = []
    private var currentActivePathLabel: String = "UDP 直连"
    private var currentActivePathShort: String = "UDP 直连"
    private var currentActiveRelayServer: String = ""
    private var currentSoundMuted: Bool = false
    private var currentVdCount: UInt32 = 0
    private var currentPhysicalOff: Bool = false
    private var currentBlockInput: Bool = false
    private var currentDisplays: [RemoteDisplayItem] = []
    private var currentVirtualDisplayAvailable: Bool = false
    private var currentMicDevice: String = ""
    private struct CachedCursorShape {
        let id: UInt32
        let width: Int
        let height: Int
        let hotX: Int
        let hotY: Int
        let rgba: Data
    }

    private var currentSharedFolders: [[String: Any]] = []
    private var currentFolderMountNote: String = ""
    private var sessionCursorShapes: [UInt32: CachedCursorShape] = [:]
    private var sessionCursorStates: [UInt32: (shapeId: UInt32, visible: Bool)] = [:]
    private var pendingOpenNewVirtualWindow: Bool = false
    private var virtualResizeTimer: Timer?
    private var clientStatsTimer: Timer?
    private var hostPollTimer: Timer?
    private var lastPushedHostSnapJson: String = ""
    private var decodedFramesThisSec: UInt32 = 0
    private var lastDecodeMs: Float = 0
    private var statsLock = NSLock()
    private var lastSentVirtualSize: (UInt32, UInt32) = (0, 0)
    private var appStopping: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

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

        // Sync initial close_to_tray & check_updates settings from config.toml
        let initRaw = appClient.call(cmd: "state", argsJson: "null")
        if let sd = initRaw.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let st = root["data"] as? [String: Any] {
            self.launcher.closeToTray = st["close_to_tray"] as? Bool ?? true
            if st["check_updates"] as? Bool ?? true {
                _ = appClient.call(cmd: "update_check", argsJson: #"{"silent":true}"#)
            }
        }
        self.launcher.onConnectRequest = { [weak self] addr, name in
            self?.startSession(address: addr, name: name)
        }
        self.launcher.onCancelConnect = { [weak self] in
            self?.stopSession()
            self?.launcher.emit(event: "connect", payload: ["phase": "idle"])
        }
        self.launcher.onSubmitPairingCode = { [weak self] code in
            self?.activeSession?.submitPairingCode(code ?? "")
            if code == nil || code!.isEmpty {
                self?.launcher.emit(event: "connect", payload: ["phase": "idle"])
            } else {
                self?.launcher.emit(event: "connect", payload: ["phase": "connecting", "label": self?.currentSessionTitle ?? ""])
            }
        }
        self.launcher.onAcceptFingerprint = { [weak self] ok in
            self?.activeSession?.acceptFingerprint(ok)
            if ok {
                self?.launcher.emit(event: "connect", payload: ["phase": "connecting", "label": self?.currentSessionTitle ?? ""])
            } else {
                self?.launcher.emit(event: "connect", payload: ["phase": "idle"])
            }
        }
        self.launcher.onInviteConfirm = { [weak self] ok in
            guard let self else { return }
            let link = self.pendingInviteLink
            self.pendingInviteLink = nil
            self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            if ok, let link {
                self.startSession(address: link, name: nil)
            }
        }
        self.launcher.onPinChangedRetry = { [weak self] retry in
            guard let self else { return }
            let addr = self.currentSessionAddress
            let title = self.currentSessionTitle
            self.stopSession()
            self.launcher.emit(event: "connect", payload: ["phase": "idle"])
            if retry, !addr.isEmpty {
                let clearReq = "{\"address\":\"\(addr)\"}"
                let rawState = self.appClient.call(cmd: "clear_fingerprint", argsJson: clearReq)
                if let sd = rawState.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
                   let stateObj = parsed["data"] {
                    self.launcher.emit(event: "state", payload: stateObj)
                }
                self.startSession(address: addr, name: title.isEmpty ? nil : title)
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
            onShow: { [weak self] in
                self?.launcher.showWindow(nil)
                NSApp.activate(ignoringOtherApps: true)
            },
            onQuit: { [weak self] in
                self?.appStopping = true
                self?.stopSession()
                self?.hostService.lock()
                self?.launcher.closeToTray = false
                NSApp.terminate(nil)
            }
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        appStopping = true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "nyaremote" {
            if let invJson = NyaAppClient.parseInvite(url.absoluteString),
               let data = invJson.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                pendingInviteLink = url.absoluteString
                launcher.showWindow(nil)
                launcher.emit(event: "connect", payload: [
                    "phase": "invite",
                    "label": obj["name"] as? String ?? "远程电脑",
                    "addresses": obj["addresses"] as? [String] ?? [],
                ])
            }
        }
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

    /// Step-by-step guided wizard shown right after enabling macOS remote control
    /// if Screen Recording or Accessibility permissions are not yet granted.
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

    private func startSession(address: String, name: String?) {
        stopSession()
        let caps = VideoToolboxDecoder.probeCapabilities()

        // Support pasting a `nyaremote://pair?...` invite link directly into the address box.
        var targetAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetAddrs: [String] = []
        var pairingCode = ""
        var fingerprint = ""
        var displayName = name ?? targetAddr

        if let invJson = NyaAppClient.parseInvite(targetAddr),
           let data = invJson.data(using: .utf8),
           let inv = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            targetAddrs = inv["addresses"] as? [String] ?? []
            targetAddr = targetAddrs.first ?? targetAddr
            pairingCode = inv["code"] as? String ?? ""
            fingerprint = inv["fingerprint"] as? String ?? ""
            if let invName = inv["name"] as? String, !invName.isEmpty {
                displayName = invName
            }
        }

        let effRaw = appClient.call(cmd: "effective_settings", argsJson: "{\"address\":\"\(targetAddr)\"}")
        var swapCmdCtrl = false
        var wantHdrSetting = true
        var settingsDict: [String: Any] = [:]
        var clientName = Host.current().localizedName ?? "Mac"
        var lastDirectAddr = ""
        var relaysVal: [[String: Any]] = []
        if let d = effRaw.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let data = root["data"] as? [String: Any] {
            if fingerprint.isEmpty {
                fingerprint = data["fingerprint"] as? String ?? ""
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

        self.currentSessionTitle = displayName
        self.currentSessionAddress = targetAddr
        self.currentHostSettings = settingsDict
        self.currentSwapCmdCtrl = swapCmdCtrl
        self.currentPrintMode = settingsDict["print_mode"] as? String ?? "print"
        self.currentMode = settingsDict["mode"] as? String ?? "office"
        self.currentBitratePolicy = settingsDict["bitrate_policy"] as? String ?? "auto"
        self.currentTransportPref = settingsDict["transport"] as? String ?? "auto"
        self.currentActiveTransport = "udp"
        self.currentRouteMode = settingsDict["route_mode"] as? String ?? "auto"
        self.currentPreferredRelay = settingsDict["preferred_relay"] as? String ?? ""
        self.currentAvailableRelays = relaysVal.compactMap { item -> String? in
            let enabled = item["enabled"] as? Bool ?? true
            let srv = (item["server"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tok = (item["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (enabled && !srv.isEmpty && !tok.isEmpty) ? srv : nil
        }
        self.currentActivePathLabel = "UDP 直连"
        self.currentActivePathShort = "UDP 直连"
        self.currentActiveRelayServer = ""
        self.currentSoundMuted = !(settingsDict["audio"] as? Bool ?? true)
        self.currentVdCount = UInt32(settingsDict["vd_count"] as? Int ?? 0)
        self.currentPhysicalOff = settingsDict["physical_off"] as? Bool ?? false
        self.currentBlockInput = settingsDict["block_input"] as? Bool ?? false
        self.currentDisplays = []
        self.currentVirtualDisplayAvailable = false
        self.currentMicDevice = ""
        self.currentSharedFolders = settingsDict["shared_folders"] as? [[String: Any]] ?? []
        self.currentFolderMountNote = ""
        self.pendingOpenNewVirtualWindow = false
        launcher.emit(event: "connect", payload: ["phase": "connecting", "label": displayName])

        // Only request HDR10 passthrough on true reference HDR/XDR displays;
        // standard MacBook Air LCDs have reference EDR == 1.0 and look best with host HDR->SDR.
        let screenSupportsHdr = (NSScreen.main?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        let enableHdr = wantHdrSetting && screenSupportsHdr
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
            "max_fps": settingsDict["max_fps"] as? Int ?? 60,
            "encoder": settingsDict["encoder"] as? String ?? "auto",
            "codec": settingsDict["codec"] as? String ?? "auto",
            "chroma": settingsDict["chroma"] as? String ?? "auto",
            "audio": settingsDict["audio"] as? Bool ?? true,
            "clipboard": settingsDict["clipboard"] as? Bool ?? true,
            "multi_window": settingsDict["multi_window"] as? Bool ?? false,
            "vd_count": settingsDict["vd_count"] as? Int ?? 0,
            "physical_off": settingsDict["physical_off"] as? Bool ?? false,
            "block_input": settingsDict["block_input"] as? Bool ?? false,
            "vd_width": settingsDict["vd_width"] as? Int ?? 1920,
            "vd_height": settingsDict["vd_height"] as? Int ?? 1080,
            "transport": settingsDict["transport"] as? String ?? "auto",
            "route_mode": settingsDict["route_mode"] as? String ?? "auto",
            "preferred_relay": settingsDict["preferred_relay"] as? String ?? "",
            "last_direct_addr": lastDirectAddr,
            "relays": relaysVal,
            "video_transport": settingsDict["video_transport"] as? String ?? "auto",
            "shared_folders": settingsDict["shared_folders"] as? [[String: Any]] ?? [],
            "hdr": enableHdr,
            "has_hevc": caps.hevc,
            "has_av1": caps.av1,
            "has_444": caps.yuv444,
            "has_10bit": caps.tenBit && enableHdr,
        ]
        guard let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
              let cfgJson = String(data: cfgData, encoding: .utf8) else { return }

        do {
            let session = try NyaSessionClient(dataDir: dataDir, configJson: cfgJson)
            self.activeSession = session
            let audio = AudioEngine()
            audio.isMuted = currentSoundMuted
            audio.startPlayback()
            self.audioEngine = audio

            let clip = ClipboardBridge(session: session)
            clip.start()
            self.clipboard = clip

            let gp = GamepadManager(session: session)
            gp.start()
            self.gamepad = gp

            self.clientStatsTimer?.invalidate()
            self.clientStatsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak session] _ in
                guard let self, let session else { return }
                self.statsLock.lock()
                let fps = self.decodedFramesThisSec
                let decMs = self.lastDecodeMs
                self.decodedFramesThisSec = 0
                self.statsLock.unlock()
                session.sendClientStats(decodeMsP50: decMs, renderMsP50: 0.5, framesDropped: 0, fps: fps)
            }

            startSessionLoops(session: session, address: targetAddr, swapCmdCtrl: swapCmdCtrl)
        } catch {
            launcher.emit(event: "connect", payload: ["phase": "idle"])
            launcher.emit(event: "notice", payload: ["kind": "error", "text": error.localizedDescription])
        }
    }

    private func openDisplayWindow(slot: UInt32, title: String, session: NyaSessionClient, swapCmdCtrl: Bool) {
        let win = RemoteDisplayWindowController(
            slot: slot,
            hostTitle: title,
            session: session,
            swapCmdCtrl: swapCmdCtrl,
            initialMode: currentMode,
            initialBitratePolicy: currentBitratePolicy,
            initialTransport: currentTransportPref,
            initialRouteMode: currentRouteMode,
            initialPreferredRelay: currentPreferredRelay,
            availableRelays: currentAvailableRelays,
            initialSoundMuted: currentSoundMuted,
            initialVdCount: currentVdCount,
            initialPhysicalOff: currentPhysicalOff,
            initialBlockInput: currentBlockInput
        )
        win.updateSessionInfo(
            displays: currentDisplays,
            virtualDisplayAvailable: currentVirtualDisplayAvailable,
            micDevice: currentMicDevice
        )
        win.sharedFolders = currentSharedFolders
        win.folderMountNote = currentFolderMountNote
        win.updateTransport(
            currentActiveTransport,
            pathLabel: currentActivePathLabel,
            pathShort: currentActivePathShort,
            relayServer: currentActiveRelayServer
        )
        win.onDisconnect = { [weak self] in self?.stopSession() }
        win.onSoundMuteToggle = { [weak self] muted in
            guard let self else { return }
            self.currentSoundMuted = muted
            self.audioEngine?.isMuted = muted
            for (_, w) in self.displayWindows { w.updateSoundMuted(muted) }
            self.persistCurrentHostSettings(["audio": !muted])
        }
        win.onModeChanged = { [weak self] mode in
            guard let self else { return }
            self.currentMode = mode
            for (_, w) in self.displayWindows {
                w.isGameMode = (mode == "game")
            }
            self.persistCurrentHostSettings(["mode": mode])
        }
        win.onBitratePolicyChanged = { [weak self] policy in
            guard let self else { return }
            self.currentBitratePolicy = policy
            for (_, w) in self.displayWindows { w.bitratePolicy = policy }
            self.persistCurrentHostSettings(["bitrate_policy": policy])
        }
        win.onSwapCmdCtrlChanged = { [weak self] swap in
            guard let self else { return }
            self.currentSwapCmdCtrl = swap
            for (_, w) in self.displayWindows { w.swapCmdCtrl = swap }
            self.persistCurrentHostSettings(["swap_cmd_ctrl": swap])
        }
        win.onPrimaryDisplaySwitched = { [weak self] displayId in
            self?.persistCurrentHostSettings(["display": Int(displayId)])
        }
        win.onMicToggle = { [weak self, weak session] enabled in
            guard let self, let session else { return }
            if enabled {
                self.audioEngine?.startMicrophone { opus, tsUs in
                    session.sendMicOpus(opus, tsUs: tsUs)
                }
            } else {
                self.audioEngine?.stopMicrophone()
            }
        }
        win.onDisplaySetupChanged = { [weak self, weak session] vdCount, physicalOff, blockInput, vdW, vdH in
            guard let self, let session else { return }
            self.currentVdCount = vdCount
            self.currentPhysicalOff = physicalOff && vdCount > 0
            self.currentBlockInput = blockInput
            for (_, w) in self.displayWindows {
                w.updateDisplaySetupState(vdCount: self.currentVdCount, physicalOff: self.currentPhysicalOff, blockInput: self.currentBlockInput)
            }
            session.setDisplaySetup(
                vdCount: self.currentVdCount,
                physicalOff: self.currentPhysicalOff,
                blockInput: self.currentBlockInput,
                vdWidth: vdW,
                vdHeight: vdH
            )
            var patch: [String: Any] = [
                "vd_count": Int(self.currentVdCount),
                "physical_off": self.currentPhysicalOff,
                "block_input": self.currentBlockInput,
            ]
            if vdW > 0 && vdH > 0 {
                patch["vd_width"] = Int(vdW)
                patch["vd_height"] = Int(vdH)
            }
            self.persistCurrentHostSettings(patch)
        }
        win.onOpenNewWindow = { [weak self, weak session] displayId in
            guard let self, let session else { return }
            var nextSlot: UInt32 = 1
            while self.displayWindows[nextSlot] != nil { nextSlot += 1 }
            self.openDisplayWindow(slot: nextSlot, title: self.currentSessionTitle, session: session, swapCmdCtrl: self.currentSwapCmdCtrl)
            session.switchDisplay(slot: nextSlot, displayId: displayId)
        }
        win.onCreateVirtualAndOpenWindow = { [weak self, weak session] in
            guard let self, let session, self.currentVdCount < 4 else { return }
            self.currentVdCount += 1
            self.pendingOpenNewVirtualWindow = true
            for (_, w) in self.displayWindows {
                w.updateDisplaySetupState(vdCount: self.currentVdCount, physicalOff: self.currentPhysicalOff, blockInput: self.currentBlockInput)
            }
            session.setDisplaySetup(
                vdCount: self.currentVdCount,
                physicalOff: self.currentPhysicalOff,
                blockInput: self.currentBlockInput,
                vdWidth: 1920,
                vdHeight: 1080
            )
            self.persistCurrentHostSettings(["vd_count": Int(self.currentVdCount)])
        }
        win.onTransportChanged = { [weak self, weak session] pref in
            guard let self, let session else { return }
            self.currentTransportPref = pref
            for (_, w) in self.displayWindows { w.transportPref = pref }
            self.persistCurrentHostSettings(["transport": pref])
            session.setTransport(pref)
        }
        win.onRouteChanged = { [weak self, weak session] mode, relay in
            guard let self, let session else { return }
            self.currentRouteMode = mode
            self.currentPreferredRelay = relay
            for (_, w) in self.displayWindows {
                w.routeModePref = mode
                w.preferredRelay = relay
            }
            self.persistCurrentHostSettings(["route_mode": mode, "preferred_relay": relay])
            session.setRoute(mode: mode, preferredRelay: relay)
        }
        win.onTakeControl = { [weak session] kick in
            session?.takeControl(kick: kick)
        }
        win.onUpdateSharedFolders = { [weak self, weak session] folders in
            guard let self, let session else { return }
            self.currentSharedFolders = folders
            for (_, w) in self.displayWindows { w.sharedFolders = folders }
            self.persistCurrentHostSettings(["shared_folders": folders])
            if let data = try? JSONSerialization.data(withJSONObject: folders),
               let json = String(data: data, encoding: .utf8) {
                session.updateSharedFolders(json: json)
            }
        }
        if slot == 0 {
            win.onWindowBackingSizeChanged = { [weak self, weak session] w, h in
                guard let self, let session, self.currentVdCount > 0 else { return }
                guard w >= 640, h >= 480 else { return }
                if self.lastSentVirtualSize == (w, h) { return }
                self.virtualResizeTimer?.invalidate()
                self.virtualResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self, weak session] _ in
                    guard let self, let session, self.currentVdCount > 0 else { return }
                    self.lastSentVirtualSize = (w, h)
                    session.setDisplaySetup(
                        vdCount: self.currentVdCount,
                        physicalOff: self.currentPhysicalOff,
                        blockInput: self.currentBlockInput,
                        vdWidth: w,
                        vdHeight: h
                    )
                }
            }
        }
        let dec = VideoToolboxDecoder()
        var loggedFirstDecode = false
        dec.onError = { msg in
            ClientLogger.log("[NyaVideo slot=\(slot)] decode error: \(msg)")
        }
        dec.onFrameDecoded = { [weak self, weak win] pb, hdr in
            if !loggedFirstDecode {
                loggedFirstDecode = true
                ClientLogger.log("[NyaVideo slot=\(slot)] first frame decoded: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) hdr=\(hdr)")
            }
            if let self {
                self.statsLock.lock()
                self.decodedFramesThisSec += 1
                self.statsLock.unlock()
            }
            win?.videoView.present(pixelBuffer: pb, hdr: hdr)
        }
        displayWindows[slot] = win
        decoders[slot] = dec
        for (_, cs) in sessionCursorShapes {
            win.updateCursorShape(id: cs.id, width: cs.width, height: cs.height, hotX: cs.hotX, hotY: cs.hotY, rgba: cs.rgba)
        }
        if let st = sessionCursorStates[slot] {
            win.updateCursorState(shapeId: st.shapeId, visible: st.visible)
        }
        win.showWindow(nil)
        win.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Request a fresh keyframe once the decoder & window are ready.
        session.requestKeyframe(slot: slot)
    }

    private func startSessionLoops(session: NyaSessionClient, address: String, swapCmdCtrl: Bool) {
        // Event poll loop: stay alive as long as this session is the active session.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                guard let self, self.activeSession === session else { break }
                guard let evJson = session.pollEvent(timeoutMs: 100) else { continue }
                guard let data = evJson.data(using: .utf8),
                      let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = ev["type"] as? String else { continue }
                DispatchQueue.main.async {
                    guard self.activeSession === session else { return }
                    self.handleSessionEvent(type: type, ev: ev, session: session, address: address, swapCmdCtrl: swapCmdCtrl)
                }
            }
        }

        // Video pull loop
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var buf = Data(count: 2 * 1024 * 1024)
            var meta = NyaVideoFrameMeta()
            while true {
                let rc = session.nextVideo(into: &buf, meta: &meta, timeoutMs: 50)
                if rc == -1 { break }
                if rc == 0 { continue }
                if rc == -2 {
                    buf = Data(count: Int(meta.length) + 4096)
                    continue
                }
                let payload = buf.prefix(Int(rc))
                if let dec = self?.decoders[meta.slot] {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    dec.decode(payload: Data(payload), codec: meta.codec, chroma: meta.chroma, hdr: meta.hdr)
                    let elapsedMs = Float((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    if let self {
                        self.statsLock.lock()
                        self.lastDecodeMs = elapsedMs
                        self.statsLock.unlock()
                    }
                }
            }
        }

        // Audio pull loop
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var buf = Data(count: 4096)
            while true {
                let rc = session.nextAudio(into: &buf, timeoutMs: 25)
                if rc == -1 { break }
                if rc > 0 {
                    self?.audioEngine?.enqueueDatagram(Data(buf.prefix(Int(rc))))
                }
            }
        }
    }

    private func handleSessionEvent(type: String, ev: [String: Any], session: NyaSessionClient, address: String, swapCmdCtrl: Bool) {
        switch type {
        case "connected":
            let actualAddr = ev["address"] as? String ?? address
            let serverName = ev["server_name"] as? String ?? actualAddr
            let fp = ev["fingerprint"] as? String ?? ""
            let via = ev["transport"] as? String ?? "udp"
            let pathLabel = ev["path_label"] as? String ?? via.uppercased()
            let pathShort = ev["path_short"] as? String ?? pathLabel
            let relayServer = ev["relay_server"] as? String ?? ""
            let p2pFallbackNotice = ev["p2p_fallback_notice"] as? String ?? ""
            let directAddr = ev["direct_addr"] as? String ?? ""
            self.currentSessionAddress = actualAddr
            self.currentActiveTransport = via
            self.currentActivePathLabel = pathLabel
            self.currentActivePathShort = pathShort
            self.currentActiveRelayServer = relayServer
            self.currentSessionTitle = serverName
            let reqObj: [String: Any] = [
                "address": actualAddr,
                "server_name": serverName,
                "fingerprint": fp,
                "direct_addr": directAddr,
            ]
            if let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
               let reqJson = String(data: reqData, encoding: .utf8) {
                let rawState = appClient.call(cmd: "record_connected", argsJson: reqJson)
                if let sd = rawState.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
                   let stateObj = parsed["data"] {
                    launcher.emit(event: "state", payload: stateObj)
                }
            }
            launcher.emit(event: "connect", payload: ["phase": "idle"])
            if displayWindows[0] == nil {
                openDisplayWindow(slot: 0, title: serverName, session: session, swapCmdCtrl: swapCmdCtrl)
            }
            for (_, w) in displayWindows {
                w.updateTransport(via, pathLabel: pathLabel, pathShort: pathShort, relayServer: relayServer)
                w.updateReconnectBanner(attempt: 0, reason: "")
                if !p2pFallbackNotice.isEmpty {
                    w.showNotice(p2pFallbackNotice)
                }
            }
        case "reconnecting":
            let attempt = ev["attempt"] as? Int ?? 1
            let reason = ev["reason"] as? String ?? ""
            for (_, w) in displayWindows {
                w.updateReconnectBanner(attempt: attempt, reason: reason)
            }
        case "session_role":
            let controlling = ev["controlling"] as? Bool ?? true
            let controller = ev["controller"] as? String ?? ""
            let viewers = ev["viewers"] as? [String] ?? []
            for (_, w) in displayWindows {
                w.updateSessionRole(controlling: controlling, controller: controller, viewers: viewers)
            }
        case "need_pairing_code":
            let label = ev["label"] as? String ?? address
            launcher.emit(event: "connect", payload: ["phase": "pairing", "label": label])
        case "verify_fingerprint":
            let label = ev["label"] as? String ?? address
            let fp = ev["fingerprint"] as? String ?? ""
            launcher.emit(event: "connect", payload: ["phase": "verify", "label": label, "fingerprint": fp])
        case "session_info":
            let vdAvail = ev["virtual_display_available"] as? Bool ?? false
            let micDev = ev["mic_device"] as? String ?? ""
            self.currentVirtualDisplayAvailable = vdAvail
            self.currentMicDevice = micDev
            if let arr = ev["displays"] as? [[String: Any]] {
                let items = parseDisplayItems(arr)
                self.currentDisplays = items
                for (_, w) in displayWindows {
                    w.updateSessionInfo(displays: items, virtualDisplayAvailable: vdAvail, micDevice: micDev)
                }
            }
        case "display_changed":
            if let arr = ev["displays"] as? [[String: Any]] {
                let items = parseDisplayItems(arr)
                self.currentDisplays = items
                for (_, w) in displayWindows { w.updateDisplays(items) }
                if pendingOpenNewVirtualWindow {
                    let activeIds = Set(displayWindows.values.map { $0.activeDisplayId })
                    if let newVirt = items.last(where: { $0.isVirtual && !activeIds.contains($0.id) }) {
                        pendingOpenNewVirtualWindow = false
                        var nextSlot: UInt32 = 1
                        while displayWindows[nextSlot] != nil { nextSlot += 1 }
                        openDisplayWindow(slot: nextSlot, title: currentSessionTitle, session: session, swapCmdCtrl: swapCmdCtrl)
                        session.switchDisplay(slot: nextSlot, displayId: newVirt.id)
                    }
                }
            }
        case "cursor_shape":
            if let id = ev["id"] as? Int,
               let w = ev["width"] as? Int,
               let h = ev["height"] as? Int,
               let hx = ev["hot_x"] as? Int,
               let hy = ev["hot_y"] as? Int,
               let b64 = ev["rgba_b64"] as? String,
               let rgba = Data(base64Encoded: b64) {
                let uid = UInt32(truncatingIfNeeded: id)
                if sessionCursorShapes.count >= 256 && sessionCursorShapes[uid] == nil {
                    sessionCursorShapes.removeAll(keepingCapacity: true)
                }
                sessionCursorShapes[uid] = CachedCursorShape(id: uid, width: w, height: h, hotX: hx, hotY: hy, rgba: rgba)
                for (_, win) in displayWindows {
                    win.updateCursorShape(id: uid, width: w, height: h, hotX: hx, hotY: hy, rgba: rgba)
                }
            }
        case "cursor_state":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            let shapeId = UInt32(truncatingIfNeeded: ev["shape_id"] as? Int ?? 0)
            let visible = ev["visible"] as? Bool ?? true
            sessionCursorStates[slot] = (shapeId, visible)
            displayWindows[slot]?.updateCursorState(shapeId: shapeId, visible: visible)
        case "stream_started":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            if displayWindows[slot] == nil {
                openDisplayWindow(slot: slot, title: currentSessionTitle.isEmpty ? address : currentSessionTitle, session: session, swapCmdCtrl: swapCmdCtrl)
            }
            let displayId = UInt32(ev["display_id"] as? Int ?? 0)
            let width = ev["width"] as? Int ?? 0
            let height = ev["height"] as? Int ?? 0
            let codec = ev["codec"] as? Int ?? 1
            let enc = ev["encoder_name"] as? String ?? ""
            let hdr = ev["hdr"] as? Bool ?? false
            let mode = ev["mode"] as? Int ?? 1
            displayWindows[slot]?.updateStreamStarted(
                displayId: displayId,
                width: width,
                height: height,
                codec: codec,
                encoderName: enc,
                hdr: hdr,
                mode: mode
            )
        case "clipboard_text":
            if let text = ev["text"] as? String { clipboard?.applyRemoteText(text) }
        case "clipboard_image":
            if let b64 = ev["dib_b64"] as? String, let dib = Data(base64Encoded: b64) {
                clipboard?.applyRemoteDibImage(dib)
            }
        case "print_pdf":
            if let path = ev["path"] as? String {
                PrintHandler.handle(pdfUrl: URL(fileURLWithPath: path), mode: currentPrintMode)
            }
        case "file_progress":
            let tid = (ev["transfer_id"] as? NSNumber)?.uint64Value ?? 0
            let dir = ev["direction"] as? String ?? "recv"
            let name = ev["name"] as? String ?? "文件"
            let done = (ev["done"] as? NSNumber)?.uint64Value ?? 0
            let total = (ev["total"] as? NSNumber)?.uint64Value ?? 0
            let finished = ev["finished"] as? Bool ?? false
            let ok = ev["ok"] as? Bool ?? true
            displayWindows[0]?.updateFileProgress(
                transferId: tid,
                direction: dir,
                name: name,
                done: done,
                total: total,
                finished: finished,
                ok: ok
            )
        case "folder_mount_status":
            let mounted = ev["mounted"] as? Bool ?? false
            let mp = ev["mount_point"] as? String ?? ""
            let msg = ev["message"] as? String ?? ""
            let note = mounted ? "已挂载至 \(mp)" : (msg.isEmpty ? "未挂载" : msg)
            self.currentFolderMountNote = note
            for (_, w) in displayWindows { w.folderMountNote = note }
        case "file_received":
            if let name = ev["name"] as? String {
                let purpose = ev["purpose"] as? Int ?? 1
                if purpose == 2, let path = ev["path"] as? String {
                    clipboard?.applyRemoteFiles([path])
                    launcher.emit(event: "notice", payload: ["kind": "ok", "text": "已同步剪贴板文件，可直接 ⌘V 粘贴：\(name)"])
                } else {
                    launcher.emit(event: "notice", payload: ["kind": "ok", "text": "已接收文件：\(name)"])
                }
            }
        case "file_sent":
            if let name = ev["name"] as? String, let ok = ev["ok"] as? Bool {
                launcher.emit(event: "notice", payload: ["kind": ok ? "ok" : "error", "text": ok ? "已发送文件：\(name)" : "发送失败：\(name)"])
            }
        case "gamepad_rumble":
            let idx = UInt32(ev["index"] as? Int ?? 0)
            let large = UInt32(ev["large_motor"] as? Int ?? 0)
            let small = UInt32(ev["small_motor"] as? Int ?? 0)
            gamepad?.rumble(index: idx, largeMotor: large, smallMotor: small)
        case "file_offer":
            let tid = (ev["transfer_id"] as? NSNumber)?.uint64Value ?? 0
            let topPaths = ev["top_paths"] as? [String] ?? []
            if tid != 0, !topPaths.isEmpty {
                clipboard?.registerPromisedFileOffer(transferId: tid, topLevelTargetPaths: topPaths)
            }
        case "pong":
            if let rtt = ev["rtt_ms"] as? Double {
                for (_, w) in displayWindows { w.updateRtt(rttMs: rtt) }
            }
        case "server_stats":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            let fps = ev["fps"] as? Int ?? 0
            let kbps = ev["bitrate_kbps"] as? Int ?? 0
            let targetKbps = ev["target_kbps"] as? Int ?? 0
            let encP50 = ev["encode_ms_p50"] as? Double ?? 0
            let encP99 = ev["encode_ms_p99"] as? Double ?? 0
            let capP50 = ev["capture_ms_p50"] as? Double ?? 0
            let rtt = ev["path_rtt_ms"] as? Double ?? 0
            let loss = ev["path_loss_pct"] as? Double ?? 0
            let fec = ev["fec_percent"] as? Int ?? 0
            let bitrateNote = ev["bitrate_note"] as? String ?? ""
            let note = ev["capture_note"] as? String ?? ""
            displayWindows[slot]?.updateStats(
                fps: fps,
                bitrateKbps: kbps,
                targetKbps: targetKbps,
                encodeMsP50: encP50,
                encodeMsP99: encP99,
                captureMsP50: capP50,
                rttMs: rtt,
                lossPct: loss,
                fecPercent: fec,
                bitrateNote: bitrateNote,
                captureNote: note
            )
        case "disconnected":
            launcher.emit(event: "connect", payload: ["phase": "idle"])
            if let reason = ev["reason"] as? String, !reason.isEmpty {
                launcher.emit(event: "notice", payload: ["kind": "error", "text": reason])
            }
            stopSession()
        default:
            break
        }
    }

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
                        self.stopSession()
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

    private func persistCurrentHostSettings(_ patch: [String: Any]) {
        guard !currentSessionAddress.isEmpty else { return }
        for (k, v) in patch {
            currentHostSettings[k] = v
        }
        let reqObj: [String: Any] = [
            "address": currentSessionAddress,
            "defaults": currentHostSettings,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
              let reqJson = String(data: reqData, encoding: .utf8) else { return }
        let rawState = appClient.call(cmd: "save_defaults", argsJson: reqJson)
        if let sd = rawState.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let stateObj = parsed["data"] {
            launcher.emit(event: "state", payload: stateObj)
        }
    }

    private func parseDisplayItems(_ arr: [[String: Any]]) -> [RemoteDisplayItem] {
        return arr.map { d in
            RemoteDisplayItem(
                id: UInt32(d["id"] as? Int ?? 0),
                name: d["name"] as? String ?? "",
                width: d["width"] as? Int ?? 0,
                height: d["height"] as? Int ?? 0,
                refreshHz: d["refresh_hz"] as? Int ?? 60,
                primary: d["primary"] as? Bool ?? false,
                hdr: d["hdr"] as? Bool ?? false,
                isVirtual: d["is_virtual"] as? Bool ?? false,
                virtualIndex: UInt32(d["virtual_index"] as? Int ?? 0)
            )
        }
    }

    private var isStoppingSession = false

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "NyaRemoteControl")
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

        // Window menu
        let winMenuItem = NSMenuItem()
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winMenuItem.submenu = winMenu
        mainMenu.addItem(winMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func stopSession() {
        guard !isStoppingSession else { return }
        isStoppingSession = true
        defer { isStoppingSession = false }

        virtualResizeTimer?.invalidate()
        virtualResizeTimer = nil
        clientStatsTimer?.invalidate()
        clientStatsTimer = nil
        lastSentVirtualSize = (0, 0)
        sessionCursorShapes.removeAll()
        sessionCursorStates.removeAll()

        clipboard?.stop(); clipboard = nil
        gamepad?.stop(); gamepad = nil
        audioEngine?.stop(); audioEngine = nil
        activeSession?.stop(); activeSession = nil

        let currentDecoders = decoders
        decoders.removeAll()
        for (_, d) in currentDecoders { d.invalidate() }

        let currentWindows = displayWindows
        displayWindows.removeAll()
        for (_, w) in currentWindows {
            w.onDisconnect = nil
            w.close()
        }
    }
}
