import AppKit
import CoreGraphics
import Foundation
import Metal

/// Entry point for `nya-host-agent` (runs as Aqua / LoginWindow LaunchAgent).
/// Bridges multi-slot `ScreenCaptureEngine` + `VideoToolboxEncoder` + `CursorCapturer`
/// + `InputInjector` + `VirtualDisplayAndPrivacy` to `nya-host-daemon` over `/var/run/nyaremote-agent.sock`.

let hasScreenRecording = CGPreflightScreenCaptureAccess()
let hasAccessibility = AXIsProcessTrusted()

if CommandLine.arguments.contains("--check") {
    print("screenRecording=\(hasScreenRecording) accessibility=\(hasAccessibility) virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported)")
    exit(0)
}

if CommandLine.arguments.contains("--request-screen-recording") {
    let granted = CGRequestScreenCaptureAccess()
    print("screenRecording=\(granted)")
    exit(0)
}

if CommandLine.arguments.contains("--request-accessibility") {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let granted = AXIsProcessTrustedWithOptions(opts)
    print("accessibility=\(granted)")
    exit(0)
}

if CommandLine.arguments.contains("--diag") {
    let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "Apple GPU"
    let av1Hw = VideoToolboxEncoder.isAv1HardwareEncodeSupported
    let displays = ScreenCaptureEngine.enumerateDisplays()
    print("权限与图形硬件:")
    print("  屏幕录制权限 (Screen Recording): \(hasScreenRecording ? "已授权" : "未授权")")
    print("  辅助功能权限 (Accessibility):    \(hasAccessibility ? "已授权" : "未授权")")
    print("  Metal GPU:                       \(gpuName)")
    print("  VideoToolbox H.264 / HEVC:       硬件加速支持 (含 4:4:4 / Main10 HDR10)")
    print("  VideoToolbox AV1 硬件编码:       \(av1Hw ? "硬件加速支持" : "当前芯片不支持硬件 AV1 编码（自动使用 HEVC）")")
    print("  虚拟显示器 (CGVirtualDisplay):   \(VirtualDisplayAndPrivacy.isVirtualDisplaySupported ? "支持" : "不支持")")
    print("  系统音频采集 (ScreenCaptureKit): 支持 (48kHz 双声道 Opus)")
    print("")
    print("当前活跃显示器 (\(displays.count) 台):")
    for d in displays {
        print("  - ID=\(d.id) \"\(d.name)\": \(d.pixelWidth)x\(d.pixelHeight) px (逻辑 \(Int(d.logicalBounds.width))x\(Int(d.logicalBounds.height))) @ \(d.refreshHz)Hz\(d.primary ? " [主屏]" : "")\(d.hdr ? " [HDR]" : "")\(d.isVirtual ? " [虚拟屏 #\(d.virtualIndex)]" : "")")
    }
    exit(0)
}

let agentApp = NSApplication.shared
agentApp.setActivationPolicy(.prohibited)

NSLog("nya-host-agent started (screenRecording=\(hasScreenRecording), accessibility=\(hasAccessibility), virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported))")

final class SlotPipeline {
    let slot: UInt8
    let capture = ScreenCaptureEngine()
    var encoder: VideoToolboxEncoder?
    var forceNextKeyframe = false

    init(slot: UInt8) {
        self.slot = slot
    }

    func stop() async {
        await capture.stop()
        encoder = nil
    }
}

let agentSock = ProcessInfo.processInfo.environment["NYA_AGENT_SOCK"] ?? "/var/run/nyaremote-agent.sock"
let sessionType = ProcessInfo.processInfo.environment["NYA_SESSION_TYPE"] ?? (geteuid() == 0 ? "loginwindow" : "aqua")

let bridge = DaemonBridge(socketPath: agentSock)
let injector = InputInjector()
let privacy = VirtualDisplayAndPrivacy()
let cursor = CursorCapturer()
let caretTracker = CaretTracker()
let clipboard = HostClipboardMonitor()
let virtualMic = VirtualMicPlayer()

var activeWebDavMountPath: String?

// Guarantee screen brightness, local input, and Finder mounts are restored on SIGTERM/SIGINT.
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let cleanShutdown = {
    privacy.restoreEverythingImmediately()
    virtualMic.stop()
    if let mp = activeWebDavMountPath {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["unmount", "force", mp]
        try? p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(atPath: mp)
    }
    exit(0)
}
sigTermSrc.setEventHandler(handler: cleanShutdown)
sigIntSrc.setEventHandler(handler: cleanShutdown)
sigTermSrc.resume()
sigIntSrc.resume()

privacy.onDisplaysChanged = {
    reportDisplaysAndHello()
    refreshCursorSlots()
}

let pipelineLock = NSLock()
var pipelines: [UInt8: SlotPipeline] = [:]
var hostAudioEnabled = true

let pasteWaitLock = NSLock()
var pasteSemaphores: [UInt64: (DispatchSemaphore, UnsafeMutablePointer<Bool>)] = [:]

func replacePipeline(slot: UInt8, with pipe: SlotPipeline) -> SlotPipeline? {
    pipelineLock.withLock {
        let old = pipelines.removeValue(forKey: slot)
        pipelines[slot] = pipe
        return old
    }
}

func removePipeline(slot: UInt8) -> SlotPipeline? {
    pipelineLock.withLock {
        pipelines.removeValue(forKey: slot)
    }
}

func takeAllPipelines() -> [SlotPipeline] {
    pipelineLock.withLock {
        let all = Array(pipelines.values)
        pipelines.removeAll()
        return all
    }
}

var lastReportedSr = hasScreenRecording
var lastReportedAx = hasAccessibility

func reportDisplaysAndHello() {
    let sr = CGPreflightScreenCaptureAccess()
    let ax = AXIsProcessTrusted()
    lastReportedSr = sr
    lastReportedAx = ax
    let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? "/tmp"
    bridge.sendAgentHello([
        "session_type": sessionType,
        "uid": Int(geteuid()),
        "user": NSUserName(),
        "downloads_dir": downloads,
        "screen_recording": sr,
        "accessibility": ax,
        "virtual_display": VirtualDisplayAndPrivacy.isVirtualDisplaySupported,
        "av1_hw": VideoToolboxEncoder.isAv1HardwareEncodeSupported,
    ])
    let list = ScreenCaptureEngine.enumerateDisplays(virtualDisplayIds: privacy.activeVirtualDisplayIds)
    bridge.sendDisplaysJson(list.map { $0.toJsonDict() })
}

func refreshCursorSlots() {
    pipelineLock.lock()
    let active = pipelines.values.map { p in
        CursorCapturer.SlotGeometry(
            slot: UInt32(p.slot),
            displayId: p.capture.capturedDisplayId,
            logicalBounds: p.capture.capturedLogicalBounds,
            pixelWidth: p.capture.capturedPixelWidth,
            pixelHeight: p.capture.capturedPixelHeight
        )
    }
    pipelineLock.unlock()
    cursor.updateSlots(active)
    caretTracker.updateSlots(active)
}

func boundsForSlot(_ slot: UInt8) -> CGRect {
    pipelineLock.lock()
    let b = pipelines[slot]?.capture.capturedLogicalBounds
    pipelineLock.unlock()
    return b ?? CGDisplayBounds(CGMainDisplayID())
}

cursor.onCursorShape = { id, w, h, hotX, hotY, rgba in
    bridge.sendCursorShape(id: id, width: w, height: h, hotX: hotX, hotY: hotY, rgba: rgba)
}

cursor.onCursorState = { shapeId, visible, x, y, slot in
    bridge.sendCursorState(shapeId: shapeId, visible: visible, x: x, y: y, slot: slot)
}

caretTracker.onCaretState = { visible, x, y, width, height, slot in
    bridge.sendCaretState(visible: visible, x: x, y: y, width: width, height: height, slot: slot)
}

bridge.onConnected = {
    cursor.resetCache()
    caretTracker.resetCache()
    reportDisplaysAndHello()
}

// Watch macOS display reconfiguration (resolution change, plug/unplug, virtual display add/remove).
NotificationCenter.default.addObserver(
    forName: NSApplication.didChangeScreenParametersNotification,
    object: nil,
    queue: .main
) { _ in
    reportDisplaysAndHello()
    refreshCursorSlots()
}

bridge.onHostConfig = { cfg in
    if let swap = cfg["swap_cmd_ctrl"] as? Bool {
        injector.swapCmdCtrl = swap
    }
    if let audio = cfg["audio"] as? Bool {
        hostAudioEnabled = audio
    }
}

bridge.onStartCapture = { cfg in
    let slot = UInt8(clamping: cfg["slot"] as? Int ?? 0)
    let displayId = CGDirectDisplayID(cfg["display_id"] as? Int ?? 0)
    let fps = cfg["fps"] as? Int ?? 60
    let requestedCodec: UInt8 = {
        if let c = cfg["codec"] as? Int, c >= 1 && c <= 3 { return UInt8(c) }
        return (cfg["hevc"] as? Bool ?? true) ? 2 : 1
    }()
    let requestedChroma = UInt8(clamping: cfg["chroma"] as? Int ?? 1)
    let wantHdr = cfg["hdr"] as? Bool ?? false
    let bitrate = cfg["bitrate_bps"] as? Int ?? 10_000_000
    let allowSw = (cfg["encoder"] as? String) == "software"

    injector.wakeDisplay()

    Task {
        let pipe = SlotPipeline(slot: slot)
        let old = replacePipeline(slot: slot, with: pipe)

        if let old {
            await old.stop()
        }

        do {
            // Start ScreenCaptureKit first so we know exact Retina pixel dimensions of the target display.
            let captureAudio = hostAudioEnabled && (slot == 0)
            if captureAudio {
                pipe.capture.onOpusAudio = { opus, tsUs in
                    bridge.sendAudioOpus(tsUs: tsUs, opus: opus)
                }
            }
            let activeVirtIds = DispatchQueue.main.sync { privacy.activeVirtualDisplayIds }
            try await pipe.capture.start(
                displayId: displayId,
                fps: fps,
                captureAudio: captureAudio,
                yuv444: requestedChroma == 2 && !wantHdr,
                hdr10: wantHdr,
                virtualDisplayIds: activeVirtIds
            )
            let w = Int32(pipe.capture.capturedPixelWidth)
            let h = Int32(pipe.capture.capturedPixelHeight)

            let enc = try VideoToolboxEncoder(
                width: w,
                height: h,
                requestedCodec: requestedCodec,
                requestedChroma: requestedChroma,
                hdr10: wantHdr,
                bitrateBps: bitrate,
                allowSoftwareFallback: allowSw
            )
            enc.onEncodedFrame = { [weak pipe] bytes, isKey, tsUs, encodeUs in
                guard let pipe else { return }
                var flags: UInt16 = isKey ? 1 : 0 // frame_flags::KEYFRAME = 1
                if enc.activeHdr10 {
                    flags |= 2 // frame_flags::HDR10 = 2
                }
                bridge.sendVideoFrame(
                    slot: slot,
                    width: UInt16(clamping: Int(w)),
                    height: UInt16(clamping: Int(h)),
                    codec: enc.activeCodecId,
                    chroma: enc.activeChromaId,
                    flags: flags,
                    tsUs: tsUs,
                    captureUs: 350,
                    encodeUs: encodeUs,
                    payloadBytes: bytes
                )
                _ = pipe
            }
            pipe.encoder = enc
            pipe.capture.onVideoBuffer = { [weak pipe] pb, pts, _ in
                guard let pipe else { return }
                let fk = pipe.forceNextKeyframe
                pipe.forceNextKeyframe = false
                pipe.encoder?.encode(pixelBuffer: pb, pts: pts, forceKeyframe: fk)
            }
            refreshCursorSlots()
            NSLog("nya-host-agent slot=%d capture started (display=%u, %dx%d @ %dfps, codec=%d, chroma=%d, hdr=%d)", slot, pipe.capture.capturedDisplayId, w, h, fps, enc.activeCodecId, enc.activeChromaId, enc.activeHdr10 ? 1 : 0)
        } catch {
            NSLog("nya-host-agent slot=%d capture start failed: %@", slot, error.localizedDescription)
        }
    }
}

bridge.onSetBitrate = { cfg in
    let slot = UInt8(clamping: cfg["slot"] as? Int ?? 0)
    guard let bps = cfg["bitrate_bps"] as? Int else { return }
    pipelineLock.lock()
    let enc = pipelines[slot]?.encoder
    pipelineLock.unlock()
    enc?.setBitrate(bps: bps)
}

bridge.onStopCapture = { cfg in
    if let singleSlot = cfg["slot"] as? Int {
        let s = UInt8(clamping: singleSlot)
        Task {
            let removed = removePipeline(slot: s)
            await removed?.stop()
            refreshCursorSlots()
        }
    } else {
        let restoreNow = cfg["restore_now"] as? Bool ?? false
        Task {
            let all = takeAllPipelines()
            for p in all {
                await p.stop()
            }
            cursor.stop()
            injector.releaseAll()
            virtualMic.stop()
            privacy.handleClientDisconnected(immediate: restoreNow)
        }
    }
}

bridge.onDisplaySetup = { cfg in
    privacy.applyDisplaySetupSync(cfg)
}

bridge.onMicOpus = { _, opus in
    virtualMic.pushOpusPacket(opus)
}

bridge.onMountWebDav = { cfg in
    let unmount = cfg["unmount"] as? Bool ?? false
    DispatchQueue.global(qos: .utility).async {
        if let prev = activeWebDavMountPath {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            p.arguments = ["unmount", "force", prev]
            try? p.run()
            p.waitUntilExit()
            try? FileManager.default.removeItem(atPath: prev)
            activeWebDavMountPath = nil
        }
        if unmount {
            bridge.sendMountStatus(mounted: false, mountPoint: "", message: "")
            return
        }
        guard let url = cfg["url"] as? String, !url.isEmpty else { return }
        let mountDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NyaRemote 共享文件夹", isDirectory: true)
        try? FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)

        let m = Process()
        m.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
        m.arguments = ["-S", "-v", "NyaRemote 共享文件夹", url, mountDir.path]
        let errPipe = Pipe()
        m.standardError = errPipe
        do {
            try m.run()
            m.waitUntilExit()
            if m.terminationStatus == 0 {
                activeWebDavMountPath = mountDir.path
                bridge.sendMountStatus(mounted: true, mountPoint: mountDir.path, message: "")
            } else {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "mount_webdav 返回 \(m.terminationStatus)"
                try? FileManager.default.removeItem(at: mountDir)
                bridge.sendMountStatus(mounted: false, mountPoint: "", message: "访达挂载失败：\(errText)")
            }
        } catch {
            try? FileManager.default.removeItem(at: mountDir)
            bridge.sendMountStatus(mounted: false, mountPoint: "", message: "访达挂载失败：\(error.localizedDescription)")
        }
    }
}

bridge.onForceKeyframe = { cfg in
    pipelineLock.lock()
    if let singleSlot = cfg["slot"] as? Int {
        pipelines[UInt8(clamping: singleSlot)]?.forceNextKeyframe = true
    } else {
        for (_, p) in pipelines {
            p.forceNextKeyframe = true
        }
    }
    pipelineLock.unlock()
}

bridge.onInputEvent = { ev in
    guard let kind = ev["kind"] as? String else { return }
    switch kind {
    case "mouse_abs":
        let slot = UInt8(clamping: ev["slot"] as? Int ?? 0)
        let nx = UInt32(clamping: ev["x"] as? Int ?? 0)
        let ny = UInt32(clamping: ev["y"] as? Int ?? 0)
        injector.moveMouseAbs(normX: nx, normY: ny, displayBounds: boundsForSlot(slot))
    case "mouse_rel":
        let dx = Int32(clamping: ev["dx"] as? Int ?? 0)
        let dy = Int32(clamping: ev["dy"] as? Int ?? 0)
        injector.moveMouseRel(dx: dx, dy: dy, clampBounds: boundsForSlot(0))
    case "mouse_btn":
        let btn = UInt32(clamping: ev["button"] as? Int ?? 1)
        let down = ev["down"] as? Bool ?? false
        injector.mouseButton(btn, down: down)
        if !down {
            caretTracker.poke()
        }
    case "wheel":
        let dx = Int32(clamping: ev["dx"] as? Int ?? 0)
        let dy = Int32(clamping: ev["dy"] as? Int ?? 0)
        injector.scroll(dx: dx, dy: dy)
    case "key":
        let sc = UInt32(clamping: ev["scancode"] as? Int ?? 0)
        let ext = ev["extended"] as? Bool ?? false
        let down = ev["down"] as? Bool ?? false
        injector.key(scancode: sc, extended: ext, down: down)
        if down {
            caretTracker.poke()
        }
    case "text":
        if let text = ev["text"] as? String {
            injector.typeUnicode(text)
            caretTracker.poke()
        }
    case "release_all":
        injector.releaseAll()
    default:
        break
    }
}

bridge.onSetClipboardText = { text in
    clipboard.applyRemoteText(text)
}

bridge.onSetClipboardImageDib = { dib in
    clipboard.applyRemoteDibImage(dib)
}

bridge.onSetClipboardFiles = { offerId, paths in
    if let tid = offerId {
        clipboard.registerPromisedFileOffer(transferId: tid, topLevelTargetPaths: paths)
    } else {
        clipboard.applyRemoteFiles(paths)
    }
}

bridge.onPasteReady = { tid, ok in
    pasteWaitLock.withLock {
        if let (sem, resPtr) = pasteSemaphores.removeValue(forKey: tid) {
            resPtr.pointee = ok
            sem.signal()
        }
    }
}

clipboard.onLocalText = { text in
    bridge.sendClipboardText(text)
}

clipboard.onLocalImageDib = { dib in
    bridge.sendClipboardImageDib(dib)
}

clipboard.onLocalFiles = { paths in
    bridge.sendClipboardFiles(paths)
}

clipboard.onFetchPromisedOffer = { tid in
    let sem = DispatchSemaphore(value: 0)
    let resPtr = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    resPtr.initialize(to: false)
    defer {
        resPtr.deinitialize(count: 1)
        resPtr.deallocate()
    }
    pasteWaitLock.withLock {
        pasteSemaphores[tid] = (sem, resPtr)
    }
    bridge.sendPasteRequest(transferId: tid)
    let waited = sem.wait(timeout: .now() + .seconds(3600))
    if waited == .timedOut {
        _ = pasteWaitLock.withLock { pasteSemaphores.removeValue(forKey: tid) }
        return false
    }
    return resPtr.pointee
}

// Periodically re-check live TCC status while any permission is missing so enabling Accessibility
// in System Settings updates the daemon & UI automatically.
let permPollTimer = DispatchSource.makeTimerSource(queue: .main)
permPollTimer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3))
permPollTimer.setEventHandler {
    if lastReportedSr && lastReportedAx { return }
    let sr = CGPreflightScreenCaptureAccess()
    let ax = AXIsProcessTrusted()
    if sr != lastReportedSr || ax != lastReportedAx {
        NSLog("nya-host-agent TCC status changed (screenRecording=%d, accessibility=%d)", sr ? 1 : 0, ax ? 1 : 0)
        reportDisplaysAndHello()
    }
}
permPollTimer.resume()

clipboard.start()
bridge.start()
agentApp.run()
