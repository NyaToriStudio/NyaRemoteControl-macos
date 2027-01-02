import AppKit
import CNyaMacCore
import NyaMacCore

/// Manages one independent remote desktop connection (`NyaSessionClient`),
/// its primary and extra display windows (`slot` 0..N), VideoToolbox decoders,
/// audio playback/mic engine, clipboard bridge, and per-host runtime settings.
final class RemoteSessionController {
    let id = UUID()
    let session: NyaSessionClient
    private let appClient: NyaAppClient

    private(set) var targetAddress: String
    private(set) var canonicalAddress: String
    private(set) var fingerprint: String
    private(set) var title: String
    private(set) var isConnected: Bool = false

    private(set) var displayWindows: [UInt32: RemoteDisplayWindowController] = [:]
    private var decoders: [UInt32: VideoToolboxDecoder] = [:]
    private var audioEngine: AudioEngine?
    private var clipboard: ClipboardBridge?

    private var hostSettings: [String: Any]
    private var swapCmdCtrl: Bool
    private var printMode: String
    private var currentMode: String
    private var bitratePolicy: String
    private var transportPref: String
    private(set) var activeTransport: String = "udp"
    private var routeMode: String
    private var preferredRelay: String
    private var availableRelays: [String]
    private(set) var activePathLabel: String = "UDP 直连"
    private(set) var activePathShort: String = "UDP 直连"
    private var activeRelayServer: String = ""
    private var soundMuted: Bool
    private var micEnabled: Bool = false
    private var wantAutoMic: Bool
    private var grabKeyboard: Bool
    private var localIme: Bool
    private var hideToolbarHandle: Bool
    private var invertScroll: Bool
    private let hwDecode: Bool
    let initialFullscreen: Bool
    private var didConsumeInitialFullscreen: Bool = false
    private var vdCount: UInt32
    private var physicalOff: Bool
    private var blockInput: Bool
    private let vdSize: String
    private let vdScale: Bool
    private let fixedVdWidth: UInt32
    private let fixedVdHeight: UInt32
    private var displays: [RemoteDisplayItem] = []
    private var virtualDisplayAvailable: Bool = false
    private var micDevice: String = ""
    private var sharedFolders: [[String: Any]]
    private var folderMountNote: String = ""

    private struct CachedCursorShape {
        let id: UInt32
        let width: Int
        let height: Int
        let hotX: Int
        let hotY: Int
        let rgba: Data
    }

    private var cursorShapes: [UInt32: CachedCursorShape] = [:]
    private var cursorStates: [UInt32: (shapeId: UInt32, visible: Bool)] = [:]
    private var caretStates: [UInt32: (visible: Bool, x: UInt32, y: UInt32, width: UInt32, height: UInt32)] = [:]
    private var pendingOpenNewVirtualWindow: Bool = false
    private var virtualResizeTimer: Timer?
    private var clientStatsTimer: Timer?
    private var decodedFramesThisSec: UInt32 = 0
    private var lastDecodeMs: Float = 0
    private let statsLock = NSLock()
    private var lastSentVirtualSize: (UInt32, UInt32) = (0, 0)
    private var isStopped: Bool = false

    // Callbacks to AppDelegate coordinator
    var onPhaseEvent: (([String: Any]) -> Void)?
    var onNotice: ((String, String) -> Void)?
    var onStateUpdated: ((Any) -> Void)?
    var onConnectedChanged: (() -> Void)?
    var onWindowOpened: ((RemoteDisplayWindowController, UInt32) -> Void)?
    var onSessionFocused: ((UUID) -> Void)?
    var onMicWillEnable: ((UUID) -> Void)?
    var onGamepadRumble: ((NyaSessionClient, UInt32, UInt32, UInt32) -> Void)?
    var onShowLauncher: (() -> Void)?
    var peerSessionsProvider: (() -> [(id: UUID, title: String, isCurrent: Bool)])?
    var onFocusPeerSession: ((UUID) -> Void)?
    var onMergeAllTabs: (() -> Void)?
    var preferTabbingProvider: (() -> Bool)?
    var useFrameAutosaveProvider: (() -> Bool)?
    var onSessionEnded: ((UUID) -> Void)?

    init(
        dataDir: String,
        appClient: NyaAppClient,
        targetAddress: String,
        canonicalAddress: String,
        fingerprint: String,
        displayName: String,
        configJson: String,
        settingsDict: [String: Any],
        swapCmdCtrl: Bool,
        availableRelays: [String]
    ) throws {
        self.appClient = appClient
        self.targetAddress = targetAddress
        self.canonicalAddress = canonicalAddress
        self.fingerprint = fingerprint
        self.title = displayName
        self.hostSettings = settingsDict
        self.swapCmdCtrl = swapCmdCtrl
        self.printMode = settingsDict["print_mode"] as? String ?? "print"
        self.currentMode = settingsDict["mode"] as? String ?? "office"
        self.bitratePolicy = settingsDict["bitrate_policy"] as? String ?? "auto"
        self.transportPref = settingsDict["transport"] as? String ?? "auto"
        self.routeMode = settingsDict["route_mode"] as? String ?? "auto"
        self.preferredRelay = settingsDict["preferred_relay"] as? String ?? ""
        self.availableRelays = availableRelays
        self.soundMuted = !(settingsDict["audio"] as? Bool ?? true)
        self.wantAutoMic = settingsDict["mic"] as? Bool ?? false
        self.grabKeyboard = settingsDict["grab_keyboard"] as? Bool ?? true
        self.localIme = settingsDict["local_ime"] as? Bool ?? false
        self.hideToolbarHandle = settingsDict["hide_toolbar_handle"] as? Bool ?? false
        self.invertScroll = settingsDict["invert_scroll"] as? Bool ?? false
        self.hwDecode = settingsDict["hw_decode"] as? Bool ?? true
        self.initialFullscreen = settingsDict["fullscreen"] as? Bool ?? false
        self.vdCount = UInt32(settingsDict["vd_count"] as? Int ?? 0)
        self.physicalOff = settingsDict["physical_off"] as? Bool ?? false
        self.blockInput = settingsDict["block_input"] as? Bool ?? false
        self.vdSize = settingsDict["vd_size"] as? String ?? "window"
        self.vdScale = settingsDict["vd_scale"] as? Bool ?? true
        self.fixedVdWidth = UInt32(max(640, settingsDict["vd_width"] as? Int ?? 1920))
        self.fixedVdHeight = UInt32(max(480, settingsDict["vd_height"] as? Int ?? 1080))
        self.sharedFolders = settingsDict["shared_folders"] as? [[String: Any]] ?? []

        self.session = try NyaSessionClient(dataDir: dataDir, configJson: configJson)

        let audio = AudioEngine()
        audio.isMuted = self.soundMuted
        audio.startPlayback()
        self.audioEngine = audio

        if settingsDict["clipboard"] as? Bool ?? true {
            let clip = ClipboardBridge(session: self.session)
            clip.start()
            self.clipboard = clip
        }
    }

    func start() {
        self.clientStatsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.statsLock.lock()
            let fps = self.decodedFramesThisSec
            let decMs = self.lastDecodeMs
            self.decodedFramesThisSec = 0
            self.statsLock.unlock()
            self.session.sendClientStats(decodeMsP50: decMs, renderMsP50: 0.5, framesDropped: 0, fps: fps)
        }
        startLoops()
    }

    func matches(query: String, canonicalQuery: String = "", queryFingerprint: String = "") -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return false }
        if id.uuidString.caseInsensitiveCompare(q) == .orderedSame {
            return true
        }
        if !queryFingerprint.isEmpty, !fingerprint.isEmpty,
           queryFingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame {
            return true
        }
        if q.lowercased().hasPrefix("fp:") {
            let fpPart = String(q.dropFirst(3)).replacingOccurrences(of: "-", with: "")
            let myFpClean = fingerprint.replacingOccurrences(of: "-", with: "")
            if !fpPart.isEmpty, !myFpClean.isEmpty, myFpClean.lowercased().hasPrefix(fpPart.lowercased()) {
                return true
            }
        }
        if canonicalAddress.caseInsensitiveCompare(q) == .orderedSame
            || targetAddress.caseInsensitiveCompare(q) == .orderedSame {
            return true
        }
        if !canonicalQuery.isEmpty,
           (canonicalAddress.caseInsensitiveCompare(canonicalQuery) == .orderedSame
            || targetAddress.caseInsensitiveCompare(canonicalQuery) == .orderedSame) {
            return true
        }
        return false
    }

    func setClipboardActive(_ active: Bool) {
        clipboard?.setActiveTarget(active)
    }

    func consumeInitialFullscreen() -> Bool {
        guard initialFullscreen, !didConsumeInitialFullscreen else { return false }
        didConsumeInitialFullscreen = true
        return true
    }

    static func clampVirtualDims(_ w: Int, _ h: Int) -> (UInt32, UInt32) {
        let cw = max(640, min(7680, w)) & ~7
        let ch = max(480, min(4320, h)) & ~1
        return (UInt32(max(640, cw)), UInt32(max(480, ch)))
    }

    static func screenBackingMetrics(for screen: NSScreen?) -> (width: UInt32, height: UInt32, scalePercent: UInt32) {
        let scr = screen ?? NSScreen.main ?? NSScreen.screens.first
        let scale = scr?.backingScaleFactor ?? 2.0
        let rawW = Int(((scr?.frame.width ?? 1920.0) * scale).rounded())
        let rawH = Int(((scr?.frame.height ?? 1080.0) * scale).rounded())
        let (w, h) = clampVirtualDims(rawW, rawH)
        let pct = UInt32(max(100, min(400, Int((scale * 100.0).rounded()))))
        return (w, h, pct)
    }

    private func effectiveVirtualScreenMetrics(
        for winCtrl: RemoteDisplayWindowController?,
        windowBackingSize: (UInt32, UInt32)? = nil
    ) -> (width: UInt32, height: UInt32, scalePercent: UInt32) {
        let screen = winCtrl?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let screenMetrics = Self.screenBackingMetrics(for: screen)
        let scalePct: UInt32 = vdScale ? screenMetrics.scalePercent : 0
        switch vdSize {
        case "fixed":
            let (w, h) = Self.clampVirtualDims(Int(fixedVdWidth), Int(fixedVdHeight))
            return (w, h, scalePct)
        case "screen":
            return (screenMetrics.width, screenMetrics.height, scalePct)
        default: // "window"
            if winCtrl?.window?.styleMask.contains(.fullScreen) == true {
                return (screenMetrics.width, screenMetrics.height, scalePct)
            }
            if let (bw, bh) = windowBackingSize, bw >= 640, bh >= 480 {
                let (w, h) = Self.clampVirtualDims(Int(bw), Int(bh))
                return (w, h, scalePct)
            }
            if let winCtrl {
                let (bw, bh) = winCtrl.currentBackingPixelSize()
                let (w, h) = Self.clampVirtualDims(Int(bw), Int(bh))
                return (w, h, scalePct)
            }
            return (screenMetrics.width, screenMetrics.height, scalePct)
        }
    }

    func disableMicrophone() {
        wantAutoMic = false
        guard micEnabled else { return }
        micEnabled = false
        audioEngine?.stopMicrophone()
        for (_, w) in displayWindows {
            w.updateMicEnabled(false)
        }
    }

    private func setMicrophoneEnabled(_ enabled: Bool, persist: Bool) {
        micEnabled = enabled
        wantAutoMic = enabled
        for (_, w) in displayWindows {
            w.updateMicEnabled(enabled)
        }
        if enabled {
            onMicWillEnable?(id)
            let sess = session
            audioEngine?.startMicrophone { opus, tsUs in
                sess.sendMicOpus(opus, tsUs: tsUs)
            }
        } else {
            audioEngine?.stopMicrophone()
        }
        if persist {
            persistHostSettings(["mic": enabled])
        }
    }

    func focusWindow(slot: UInt32? = nil) {
        let targetWin: RemoteDisplayWindowController?
        if let slot, let w = displayWindows[slot] {
            targetWin = w
        } else {
            targetWin = displayWindows[0] ?? displayWindows.values.first
        }
        guard let winCtrl = targetWin, let win = winCtrl.window else { return }
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        winCtrl.showWindow(nil)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onSessionFocused?(id)
    }

    func hasKeyWindow() -> Bool {
        displayWindows.values.contains { $0.window?.isKeyWindow == true }
    }

    func sortedDisplaySlots() -> [(slot: UInt32, label: String)] {
        displayWindows.keys.sorted().map { slot in
            let label = slot == 0 ? "\(title)（主画面）" : "\(title) — 显示器 \(slot + 1)"
            return (slot, label)
        }
    }

    func stop(notifyCoordinator: Bool = true) {
        guard !isStopped else { return }
        isStopped = true

        virtualResizeTimer?.invalidate()
        virtualResizeTimer = nil
        clientStatsTimer?.invalidate()
        clientStatsTimer = nil
        lastSentVirtualSize = (0, 0)
        cursorShapes.removeAll()
        cursorStates.removeAll()
        caretStates.removeAll()

        clipboard?.stop()
        clipboard = nil
        audioEngine?.stop()
        audioEngine = nil
        session.stop()

        let currentDecoders = decoders
        decoders.removeAll()
        for (_, d) in currentDecoders { d.invalidate() }

        let currentWindows = displayWindows
        displayWindows.removeAll()
        let closeWindows = {
            for (_, w) in currentWindows {
                w.onDisconnect = nil
                w.onSecondaryWindowClosed = nil
                w.releaseCursorAndMouseCapture()
                w.close()
            }
        }
        if Thread.isMainThread {
            closeWindows()
        } else {
            DispatchQueue.main.sync(execute: closeWindows)
        }

        if notifyCoordinator {
            onSessionEnded?(id)
        }
    }

    // MARK: - Loops & Events

    private func startLoops() {
        let sess = self.session
        let addr = self.targetAddress

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                guard let self, !self.isStopped else { break }
                guard let evJson = sess.pollEvent(timeoutMs: 100) else { continue }
                guard let data = evJson.data(using: .utf8),
                      let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = ev["type"] as? String else { continue }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.handleEvent(type: type, ev: ev, address: addr)
                }
            }
        }

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var buf = Data(count: 2 * 1024 * 1024)
            var meta = NyaVideoFrameMeta()
            while true {
                let rc = sess.nextVideo(into: &buf, meta: &meta, timeoutMs: 50)
                if rc == -1 { break }
                if rc == 0 { continue }
                if rc == -2 {
                    buf = Data(count: Int(meta.length) + 4096)
                    continue
                }
                let payload = buf.prefix(Int(rc))
                if let self, !self.isStopped, let dec = self.decoders[meta.slot] {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    dec.decode(payload: Data(payload), codec: meta.codec, chroma: meta.chroma, hdr: meta.hdr)
                    let elapsedMs = Float((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                    self.statsLock.lock()
                    self.lastDecodeMs = elapsedMs
                    self.statsLock.unlock()
                }
            }
        }

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var buf = Data(count: 4096)
            while true {
                let rc = sess.nextAudio(into: &buf, timeoutMs: 25)
                if rc == -1 { break }
                if rc > 0 {
                    self?.audioEngine?.enqueueDatagram(Data(buf.prefix(Int(rc))))
                }
            }
        }
    }

    private func openDisplayWindow(slot: UInt32) {
        let preferTabbing = preferTabbingProvider?() ?? false
        let useAutosave = (slot == 0) && (useFrameAutosaveProvider?() ?? true)
        let win = RemoteDisplayWindowController(
            slot: slot,
            hostTitle: title,
            session: session,
            swapCmdCtrl: swapCmdCtrl,
            preferTabbing: preferTabbing,
            useFrameAutosave: useAutosave,
            initialMode: currentMode,
            initialBitratePolicy: bitratePolicy,
            initialTransport: transportPref,
            initialRouteMode: routeMode,
            initialPreferredRelay: preferredRelay,
            availableRelays: availableRelays,
            initialSoundMuted: soundMuted,
            initialVdCount: vdCount,
            initialPhysicalOff: physicalOff,
            initialBlockInput: blockInput,
            initialGrabKeyboard: grabKeyboard,
            initialLocalIme: localIme,
            initialToolbarHidden: hideToolbarHandle,
            initialInvertScroll: invertScroll
        )
        win.updateSessionInfo(
            displays: displays,
            virtualDisplayAvailable: virtualDisplayAvailable,
            micDevice: micDevice
        )
        win.updateMicEnabled(micEnabled)
        win.sharedFolders = sharedFolders
        win.folderMountNote = folderMountNote
        win.updateTransport(
            activeTransport,
            pathLabel: activePathLabel,
            pathShort: activePathShort,
            relayServer: activeRelayServer
        )
        win.onShowLauncher = { [weak self] in self?.onShowLauncher?() }
        win.onBecameKey = { [weak self] in
            guard let self else { return }
            self.onSessionFocused?(self.id)
        }
        win.peerSessionsProvider = { [weak self] in
            self?.peerSessionsProvider?() ?? []
        }
        win.onFocusPeerSession = { [weak self] peerId in
            self?.onFocusPeerSession?(peerId)
        }
        win.onMergeAllTabs = { [weak self] in
            self?.onMergeAllTabs?()
        }
        win.onDisconnect = { [weak self] in
            self?.stop(notifyCoordinator: true)
        }
        win.onSecondaryWindowClosed = { [weak self] closedSlot in
            guard let self else { return }
            self.displayWindows.removeValue(forKey: closedSlot)
            if let dec = self.decoders.removeValue(forKey: closedSlot) {
                dec.invalidate()
            }
        }
        win.onSoundMuteToggle = { [weak self] muted in
            guard let self else { return }
            self.soundMuted = muted
            self.audioEngine?.isMuted = muted
            for (_, w) in self.displayWindows { w.updateSoundMuted(muted) }
            self.persistHostSettings(["audio": !muted])
        }
        win.onModeChanged = { [weak self] mode in
            guard let self else { return }
            self.currentMode = mode
            for (_, w) in self.displayWindows {
                w.isGameMode = (mode == "game")
            }
            self.persistHostSettings(["mode": mode])
        }
        win.onBitratePolicyChanged = { [weak self] policy in
            guard let self else { return }
            self.bitratePolicy = policy
            for (_, w) in self.displayWindows { w.bitratePolicy = policy }
            self.persistHostSettings(["bitrate_policy": policy])
        }
        win.onSwapCmdCtrlChanged = { [weak self] swap in
            guard let self else { return }
            self.swapCmdCtrl = swap
            for (_, w) in self.displayWindows { w.swapCmdCtrl = swap }
            self.persistHostSettings(["swap_cmd_ctrl": swap])
        }
        win.onKeyboardGrabChanged = { [weak self] grabbed in
            guard let self else { return }
            self.grabKeyboard = grabbed
            for (_, w) in self.displayWindows {
                w.applyKeyboardGrab(grabbed, promptIfDenied: false)
            }
            self.persistHostSettings(["grab_keyboard": grabbed])
        }
        win.onLocalImeChanged = { [weak self] enabled in
            guard let self else { return }
            self.localIme = enabled
            for (_, w) in self.displayWindows { w.applyLocalIme(enabled) }
            self.persistHostSettings(["local_ime": enabled])
        }
        win.onToolbarHiddenChanged = { [weak self] hidden in
            guard let self else { return }
            self.hideToolbarHandle = hidden
            for (_, w) in self.displayWindows { w.applyToolbarHidden(hidden) }
            self.persistHostSettings(["hide_toolbar_handle": hidden])
        }
        win.onInvertScrollChanged = { [weak self] inverted in
            guard let self else { return }
            self.invertScroll = inverted
            for (_, w) in self.displayWindows { w.invertScroll = inverted }
            self.persistHostSettings(["invert_scroll": inverted])
        }
        win.onPrimaryDisplaySwitched = { [weak self] displayId in
            self?.persistHostSettings(["display": Int(displayId)])
        }
        win.onMicToggle = { [weak self] enabled in
            self?.setMicrophoneEnabled(enabled, persist: true)
        }
        win.onDisplaySetupChanged = { [weak self, weak win] vdCount, physicalOff, blockInput, vdW, vdH in
            guard let self else { return }
            self.vdCount = vdCount
            self.physicalOff = physicalOff && vdCount > 0
            self.blockInput = blockInput
            for (_, w) in self.displayWindows {
                w.updateDisplaySetupState(vdCount: self.vdCount, physicalOff: self.physicalOff, blockInput: self.blockInput)
            }
            if self.vdCount == 0 && !self.blockInput && vdW == 0 && vdH == 0 {
                self.lastSentVirtualSize = (0, 0)
                self.session.setDisplaySetup(
                    vdCount: 0,
                    physicalOff: false,
                    blockInput: false,
                    vdWidth: 0,
                    vdHeight: 0,
                    scalePercent: 0
                )
            } else {
                let m = self.effectiveVirtualScreenMetrics(
                    for: win ?? self.displayWindows[0],
                    windowBackingSize: (vdW > 0 && vdH > 0) ? (vdW, vdH) : nil
                )
                self.lastSentVirtualSize = (m.width, m.height)
                self.session.setDisplaySetup(
                    vdCount: self.vdCount,
                    physicalOff: self.physicalOff,
                    blockInput: self.blockInput,
                    vdWidth: m.width,
                    vdHeight: m.height,
                    scalePercent: m.scalePercent
                )
            }
            self.persistHostSettings([
                "vd_count": Int(self.vdCount),
                "physical_off": self.physicalOff,
                "block_input": self.blockInput,
            ])
        }
        win.onOpenNewWindow = { [weak self] displayId in
            guard let self else { return }
            var nextSlot: UInt32 = 1
            while self.displayWindows[nextSlot] != nil { nextSlot += 1 }
            self.openDisplayWindow(slot: nextSlot)
            self.session.switchDisplay(slot: nextSlot, displayId: displayId)
        }
        win.onCreateVirtualAndOpenWindow = { [weak self, weak win] in
            guard let self, self.vdCount < 4 else { return }
            self.vdCount += 1
            self.pendingOpenNewVirtualWindow = true
            for (_, w) in self.displayWindows {
                w.updateDisplaySetupState(vdCount: self.vdCount, physicalOff: self.physicalOff, blockInput: self.blockInput)
            }
            let m = self.effectiveVirtualScreenMetrics(for: win ?? self.displayWindows[0])
            self.lastSentVirtualSize = (m.width, m.height)
            self.session.setDisplaySetup(
                vdCount: self.vdCount,
                physicalOff: self.physicalOff,
                blockInput: self.blockInput,
                vdWidth: m.width,
                vdHeight: m.height,
                scalePercent: m.scalePercent
            )
            self.persistHostSettings(["vd_count": Int(self.vdCount)])
        }
        win.onTransportChanged = { [weak self] pref in
            guard let self else { return }
            self.transportPref = pref
            for (_, w) in self.displayWindows { w.transportPref = pref }
            self.persistHostSettings(["transport": pref])
            self.session.setTransport(pref)
        }
        win.onRouteChanged = { [weak self] mode, relay in
            guard let self else { return }
            self.routeMode = mode
            self.preferredRelay = relay
            for (_, w) in self.displayWindows {
                w.routeModePref = mode
                w.preferredRelay = relay
            }
            self.persistHostSettings(["route_mode": mode, "preferred_relay": relay])
            self.session.setRoute(mode: mode, preferredRelay: relay)
        }
        win.onTakeControl = { [weak self] kick in
            self?.session.takeControl(kick: kick)
        }
        win.onUpdateSharedFolders = { [weak self] folders in
            guard let self else { return }
            self.sharedFolders = folders
            for (_, w) in self.displayWindows { w.sharedFolders = folders }
            self.persistHostSettings(["shared_folders": folders])
            if let data = try? JSONSerialization.data(withJSONObject: folders),
               let json = String(data: data, encoding: .utf8) {
                self.session.updateSharedFolders(json: json)
            }
        }
        if slot == 0 {
            win.onWindowBackingSizeChanged = { [weak self] w, h in
                guard let self, self.vdCount > 0, self.vdSize == "window" else { return }
                guard w >= 640, h >= 480 else { return }
                let (cw, ch) = Self.clampVirtualDims(Int(w), Int(h))
                if self.lastSentVirtualSize == (cw, ch) { return }
                self.virtualResizeTimer?.invalidate()
                self.virtualResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                    guard let self, !self.isStopped, self.vdCount > 0, self.vdSize == "window" else { return }
                    let m = self.effectiveVirtualScreenMetrics(
                        for: self.displayWindows[0],
                        windowBackingSize: (cw, ch)
                    )
                    if self.lastSentVirtualSize == (m.width, m.height) { return }
                    self.lastSentVirtualSize = (m.width, m.height)
                    self.session.setDisplaySetup(
                        vdCount: self.vdCount,
                        physicalOff: self.physicalOff,
                        blockInput: self.blockInput,
                        vdWidth: m.width,
                        vdHeight: m.height,
                        scalePercent: m.scalePercent
                    )
                }
            }
        }

        let dec = VideoToolboxDecoder(preferHardware: hwDecode)
        var loggedFirstDecode = false
        let hostLabel = self.title
        dec.onError = { msg in
            ClientLogger.log("[NyaVideo host=\(hostLabel) slot=\(slot)] decode error: \(msg)")
        }
        dec.onFrameDecoded = { [weak self, weak win] pb, hdr in
            if !loggedFirstDecode {
                loggedFirstDecode = true
                ClientLogger.log("[NyaVideo host=\(hostLabel) slot=\(slot)] first frame decoded: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) hdr=\(hdr)")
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
        for (_, cs) in cursorShapes {
            win.updateCursorShape(id: cs.id, width: cs.width, height: cs.height, hotX: cs.hotX, hotY: cs.hotY, rgba: cs.rgba)
        }
        if let st = cursorStates[slot] {
            win.updateCursorState(shapeId: st.shapeId, visible: st.visible)
        }
        if let ct = caretStates[slot] {
            win.updateCaretState(visible: ct.visible, x: ct.x, y: ct.y, width: ct.width, height: ct.height)
        }

        onWindowOpened?(win, slot)
        if slot == 0, vdCount > 0, vdSize == "window" {
            let (bw, bh) = win.currentBackingPixelSize()
            win.onWindowBackingSizeChanged?(bw, bh)
        }
        session.requestKeyframe(slot: slot)
    }

    private func handleEvent(type: String, ev: [String: Any], address: String) {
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

            self.targetAddress = actualAddr
            if !fp.isEmpty {
                self.fingerprint = fp
            }
            self.activeTransport = via
            self.activePathLabel = pathLabel
            self.activePathShort = pathShort
            self.activeRelayServer = relayServer
            if self.title.isEmpty || self.title == address {
                self.title = serverName
            }
            self.isConnected = true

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
                   let stateObj = parsed["data"] as? [String: Any],
                   let hosts = stateObj["hosts"] as? [[String: Any]] {
                    if let matched = hosts.first(where: { h in
                        let hAddr = h["address"] as? String ?? ""
                        let hName = h["name"] as? String ?? ""
                        if hAddr.caseInsensitiveCompare(actualAddr) == .orderedSame
                            || hAddr.caseInsensitiveCompare(self.canonicalAddress) == .orderedSame {
                            return true
                        }
                        if !fp.isEmpty, let shortFp = h["fingerprint_short"] as? String {
                            let cleanShort = shortFp.replacingOccurrences(of: "-", with: "")
                            if !cleanShort.isEmpty && fp.lowercased().hasPrefix(cleanShort.lowercased()) {
                                return true
                            }
                        }
                        return !hName.isEmpty && hName == self.title
                    }) {
                        if let cAddr = matched["address"] as? String, !cAddr.isEmpty {
                            self.canonicalAddress = cAddr
                        }
                        if let cName = matched["name"] as? String, !cName.isEmpty {
                            self.title = cName
                        }
                    }
                }
            }

            onPhaseEvent?(["phase": "idle"])
            onConnectedChanged?()
            ClientLogger.log("[Session host=\(title)] connected via \(pathLabel)")

            if displayWindows[0] == nil {
                openDisplayWindow(slot: 0)
            } else {
                for (slot, w) in displayWindows {
                    w.window?.title = slot == 0 ? title : "\(title) — 显示器 \(slot + 1)"
                }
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
            ClientLogger.log("[Session host=\(title)] reconnecting (#\(attempt)): \(reason)")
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
            let label = ev["label"] as? String ?? title
            onPhaseEvent?(["phase": "pairing", "label": label])

        case "verify_fingerprint":
            let label = ev["label"] as? String ?? title
            let fp = ev["fingerprint"] as? String ?? ""
            onPhaseEvent?(["phase": "verify", "label": label, "fingerprint": fp])

        case "session_info":
            let vdAvail = ev["virtual_display_available"] as? Bool ?? false
            let micDev = ev["mic_device"] as? String ?? ""
            self.virtualDisplayAvailable = vdAvail
            self.micDevice = micDev
            if let arr = ev["displays"] as? [[String: Any]] {
                let items = Self.parseDisplayItems(arr)
                self.displays = items
                for (_, w) in displayWindows {
                    w.updateSessionInfo(displays: items, virtualDisplayAvailable: vdAvail, micDevice: micDev)
                }
            } else {
                for (_, w) in displayWindows {
                    w.updateSessionInfo(displays: self.displays, virtualDisplayAvailable: vdAvail, micDevice: micDev)
                }
            }
            if self.wantAutoMic && !self.micEnabled && !micDev.isEmpty {
                self.setMicrophoneEnabled(true, persist: false)
            }

        case "display_changed":
            if let arr = ev["displays"] as? [[String: Any]] {
                let items = Self.parseDisplayItems(arr)
                self.displays = items
                for (_, w) in displayWindows { w.updateDisplays(items) }
                if pendingOpenNewVirtualWindow {
                    let activeIds = Set(displayWindows.values.map { $0.activeDisplayId })
                    if let newVirt = items.last(where: { $0.isVirtual && !activeIds.contains($0.id) }) {
                        pendingOpenNewVirtualWindow = false
                        var nextSlot: UInt32 = 1
                        while displayWindows[nextSlot] != nil { nextSlot += 1 }
                        openDisplayWindow(slot: nextSlot)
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
                if cursorShapes.count >= 256 && cursorShapes[uid] == nil {
                    cursorShapes.removeAll(keepingCapacity: true)
                }
                cursorShapes[uid] = CachedCursorShape(id: uid, width: w, height: h, hotX: hx, hotY: hy, rgba: rgba)
                for (_, win) in displayWindows {
                    win.updateCursorShape(id: uid, width: w, height: h, hotX: hx, hotY: hy, rgba: rgba)
                }
            }

        case "cursor_state":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            let shapeId = UInt32(truncatingIfNeeded: ev["shape_id"] as? Int ?? 0)
            let visible = ev["visible"] as? Bool ?? true
            cursorStates[slot] = (shapeId, visible)
            displayWindows[slot]?.updateCursorState(shapeId: shapeId, visible: visible)

        case "caret_state":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            let visible = ev["visible"] as? Bool ?? false
            let x = UInt32(clamping: ev["x"] as? Int ?? 0)
            let y = UInt32(clamping: ev["y"] as? Int ?? 0)
            let width = UInt32(clamping: ev["width"] as? Int ?? 0)
            let height = UInt32(clamping: ev["height"] as? Int ?? 0)
            caretStates[slot] = (visible, x, y, width, height)
            displayWindows[slot]?.updateCaretState(visible: visible, x: x, y: y, width: width, height: height)

        case "stream_started":
            let slot = UInt32(ev["slot"] as? Int ?? 0)
            if displayWindows[slot] == nil {
                openDisplayWindow(slot: slot)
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
                PrintHandler.handle(pdfUrl: URL(fileURLWithPath: path), mode: printMode)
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
            self.folderMountNote = note
            for (_, w) in displayWindows { w.folderMountNote = note }

        case "file_received":
            if let name = ev["name"] as? String {
                let purpose = ev["purpose"] as? Int ?? 1
                if purpose == 2, let path = ev["path"] as? String {
                    clipboard?.applyRemoteFiles([path])
                    onNotice?("ok", "[\(title)] 已同步剪贴板文件，可直接 ⌘V 粘贴：\(name)")
                } else {
                    onNotice?("ok", "[\(title)] 已接收文件：\(name)")
                }
            }

        case "file_sent":
            if let name = ev["name"] as? String, let ok = ev["ok"] as? Bool {
                onNotice?(ok ? "ok" : "error", ok ? "[\(title)] 已发送文件：\(name)" : "[\(title)] 发送失败：\(name)")
            }

        case "notice":
            if let text = ev["text"] as? String, !text.isEmpty {
                for (_, w) in displayWindows {
                    w.showNotice(text)
                }
                onNotice?("info", "[\(title)] \(text)")
            }

        case "gamepad_rumble":
            let idx = UInt32(ev["index"] as? Int ?? 0)
            let large = UInt32(ev["large_motor"] as? Int ?? 0)
            let small = UInt32(ev["small_motor"] as? Int ?? 0)
            onGamepadRumble?(session, idx, large, small)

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
            if !isConnected {
                onPhaseEvent?(["phase": "idle"])
            }
            if let reason = ev["reason"] as? String, !reason.isEmpty {
                ClientLogger.log("[Session host=\(title)] disconnected: \(reason)")
                let prefix = title.isEmpty ? "" : "[\(title)] "
                onNotice?("error", "\(prefix)\(reason)")
            }
            stop(notifyCoordinator: true)

        default:
            break
        }
    }

    private func persistHostSettings(_ patch: [String: Any]) {
        let addrKey = canonicalAddress.isEmpty ? targetAddress : canonicalAddress
        guard !addrKey.isEmpty || !fingerprint.isEmpty else { return }
        for (k, v) in patch {
            hostSettings[k] = v
        }
        let reqObj: [String: Any] = [
            "address": addrKey,
            "fingerprint": fingerprint,
            "defaults": hostSettings,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
              let reqJson = String(data: reqData, encoding: .utf8) else { return }
        let rawState = appClient.call(cmd: "save_defaults", argsJson: reqJson)
        if let sd = rawState.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let stateObj = parsed["data"] {
            onStateUpdated?(stateObj)
        }
    }

    private static func parseDisplayItems(_ arr: [[String: Any]]) -> [RemoteDisplayItem] {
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
}
