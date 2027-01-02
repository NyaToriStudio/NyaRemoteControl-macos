import Foundation
import CNyaMacCore

/// Safe Swift wrapper around the Rust `NyaAppHandle` (launcher config + JSON RPC).
public final class NyaAppClient {
    private var handle: OpaquePointer?

    public init(dataDir: String, decodeSummary: String) {
        self.handle = dataDir.withCString { dirPtr in
            decodeSummary.withCString { decPtr in
                nya_app_create(dirPtr, decPtr)
            }
        }
    }

    deinit {
        if let h = handle {
            nya_app_free(h)
        }
    }

    public func call(cmd: String, argsJson: String) -> String {
        guard let h = handle else {
            return #"{"ok":false,"error":"app handle closed"}"#
        }
        return cmd.withCString { cmdPtr in
            argsJson.withCString { argsPtr in
                guard let raw = nya_app_call_json(h, cmdPtr, argsPtr) else {
                    return #"{"ok":false,"error":"null response"}"#
                }
                defer { nya_string_free(raw) }
                return String(cString: raw)
            }
        }
    }

    public func pollEvent(timeoutMs: Int32 = 300) -> String? {
        guard let h = handle, let raw = nya_app_poll_event(h, timeoutMs) else { return nil }
        defer { nya_string_free(raw) }
        return String(cString: raw)
    }

    public static func isUpdateInProgress() -> Bool {
        return nya_is_update_in_progress()
    }

    public static func parseInvite(_ text: String) -> String? {
        return text.withCString { ptr in
            guard let raw = nya_parse_invite(ptr) else { return nil }
            defer { nya_string_free(raw) }
            return String(cString: raw)
        }
    }
}

/// Safe Swift wrapper around the Rust `NyaSessionHandle` (one active remote session).
public final class NyaSessionClient {
    private var handle: OpaquePointer?

    public init(dataDir: String, configJson: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h = dataDir.withCString { dirPtr in
            configJson.withCString { cfgPtr in
                nya_session_start(dirPtr, cfgPtr, &errPtr)
            }
        }
        if let h = h {
            self.handle = h
        } else {
            let msg: String
            if let ep = errPtr {
                msg = String(cString: ep)
                nya_string_free(ep)
            } else {
                msg = "Failed to start session"
            }
            throw NSError(domain: "NyaSession", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    deinit {
        if let h = handle {
            nya_session_free(h)
        }
    }

    public func stop() {
        if let h = handle {
            nya_session_stop(h)
        }
    }

    public func pollEvent(timeoutMs: Int32 = 100) -> String? {
        guard let h = handle, let raw = nya_session_poll_event(h, timeoutMs) else { return nil }
        defer { nya_string_free(raw) }
        return String(cString: raw)
    }

    public func submitPairingCode(_ code: String) {
        guard let h = handle else { return }
        code.withCString { nya_session_submit_pairing_code(h, $0) }
    }

    public func acceptFingerprint(_ accept: Bool) {
        guard let h = handle else { return }
        nya_session_accept_fingerprint(h, accept)
    }

    public func nextVideo(into buffer: inout Data, meta: inout NyaVideoFrameMeta, timeoutMs: Int32 = 50) -> Int32 {
        guard let h = handle else { return -1 }
        let cap = buffer.count
        return buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return nya_session_next_video(h, ptr, cap, &meta, timeoutMs)
        }
    }

    public func nextAudio(into buffer: inout Data, timeoutMs: Int32 = 20) -> Int32 {
        guard let h = handle else { return -1 }
        let cap = buffer.count
        return buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return nya_session_next_audio(h, ptr, cap, timeoutMs)
        }
    }

    public func sendMicOpus(_ data: Data, tsUs: UInt64) {
        guard let h = handle, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            nya_session_send_mic_opus(h, ptr, data.count, tsUs)
        }
    }

    public func sendMouseAbs(x: UInt32, y: UInt32, slot: UInt32) {
        if let h = handle { nya_session_send_mouse_abs(h, x, y, slot) }
    }

    public func sendMouseRel(dx: Int32, dy: Int32) {
        if let h = handle { nya_session_send_mouse_rel(h, dx, dy) }
    }

    public func sendMouseButton(_ button: UInt32, down: Bool) {
        if let h = handle { nya_session_send_mouse_button(h, button, down) }
    }

    public func sendWheel(dx: Int32, dy: Int32) {
        if let h = handle { nya_session_send_wheel(h, dx, dy) }
    }

    public func sendKey(scancode: UInt32, extended: Bool, down: Bool) {
        if let h = handle { nya_session_send_key(h, scancode, extended, down) }
    }

    public func sendText(_ text: String) {
        guard let h = handle else { return }
        text.withCString { nya_session_send_text(h, $0) }
    }

    public func sendReleaseAll() {
        if let h = handle { nya_session_send_release_all(h) }
    }

    public func sendSas() {
        if let h = handle { nya_session_send_sas(h) }
    }

    public func sendGamepad(
        index: UInt32, connected: Bool, buttons: UInt32,
        leftTrigger: UInt32, rightTrigger: UInt32,
        lx: Int32, ly: Int32, rx: Int32, ry: Int32
    ) {
        if let h = handle {
            nya_session_send_gamepad(h, index, connected, buttons, leftTrigger, rightTrigger, lx, ly, rx, ry)
        }
    }

    public func requestKeyframe(slot: UInt32) {
        if let h = handle { nya_session_request_keyframe(h, slot) }
    }

    public func switchDisplay(slot: UInt32, displayId: UInt32) {
        if let h = handle { nya_session_switch_display(h, slot, displayId) }
    }

    public func stopStream(slot: UInt32) {
        if let h = handle { nya_session_stop_stream(h, slot) }
    }

    public func setMode(_ mode: String) {
        guard let h = handle else { return }
        mode.withCString { nya_session_set_mode(h, $0) }
    }

    public func setDisplaySetup(
        vdCount: UInt32,
        physicalOff: Bool,
        blockInput: Bool,
        vdWidth: UInt32 = 0,
        vdHeight: UInt32 = 0,
        scalePercent: UInt32 = 0
    ) {
        if let h = handle {
            nya_session_set_display_setup(h, vdCount, physicalOff, blockInput, vdWidth, vdHeight, scalePercent)
        }
    }

    public func setBitratePolicy(_ policy: String) {
        guard let h = handle else { return }
        policy.withCString { nya_session_set_bitrate_policy(h, $0) }
    }

    public func setTransport(_ transport: String) {
        guard let h = handle else { return }
        transport.withCString { nya_session_set_transport(h, $0) }
    }

    public func setRoute(mode: String, preferredRelay: String) {
        guard let h = handle else { return }
        mode.withCString { m in
            preferredRelay.withCString { r in
                nya_session_set_route(h, m, r)
            }
        }
    }

    public func sendClientStats(decodeMsP50: Float, renderMsP50: Float, framesDropped: UInt32, fps: UInt32) {
        if let h = handle {
            nya_session_send_client_stats(h, decodeMsP50, renderMsP50, framesDropped, fps)
        }
    }

    public func setClipboardText(_ text: String) {
        guard let h = handle, !text.isEmpty else { return }
        let utf8 = Array(text.utf8)
        guard !utf8.isEmpty else { return }
        utf8.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            nya_session_set_clipboard_text_bytes(h, ptr, buf.count)
        }
    }

    public func setClipboardImageDib(_ data: Data) {
        guard let h = handle, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            nya_session_set_clipboard_image_dib(h, ptr, data.count)
        }
    }

    public func sendFiles(pathsJson: String) {
        guard let h = handle else { return }
        pathsJson.withCString { nya_session_send_files(h, $0) }
    }

    public func offerClipboardFiles(pathsJson: String) {
        guard let h = handle else { return }
        pathsJson.withCString { nya_session_offer_clipboard_files(h, $0) }
    }

    public func requestClipboardFiles(transferId: UInt64, forPaste: Bool) {
        if let h = handle { nya_session_request_clipboard_files(h, transferId, forPaste) }
    }

    public func fetchClipboardOffer(transferId: UInt64, timeoutMs: UInt32 = 3_600_000) -> Bool {
        guard let h = handle else { return false }
        return nya_session_fetch_clipboard_offer(h, transferId, timeoutMs)
    }

    public func cancelTransfer(_ transferId: UInt64) {
        if let h = handle { nya_session_cancel_transfer(h, transferId) }
    }

    public func takeControl(kick: Bool) {
        if let h = handle { nya_session_take_control(h, kick) }
    }

    public func updateSharedFolders(json: String) {
        guard let h = handle else { return }
        json.withCString { nya_session_update_shared_folders(h, $0) }
    }
}

/// Safe Swift wrapper around the Rust `nya-jitter` adaptive audio jitter buffer
/// (48 kHz stereo planar float32, with transparent soft-limiting on pull).
public final class NyaAudioJitterBuffer {
    private var handle: OpaquePointer?

    public init() {
        self.handle = nya_audio_jitter_create()
    }

    deinit {
        if let h = handle {
            nya_audio_jitter_free(h)
        }
    }

    public func reset() {
        if let h = handle {
            nya_audio_jitter_reset(h)
        }
    }

    @discardableResult
    public func pushPlanar(
        seq: UInt32,
        senderTsUs: UInt64,
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frames: UInt32
    ) -> Bool {
        guard let h = handle else { return false }
        return nya_audio_jitter_push_planar(h, seq, senderTsUs, left, right, frames)
    }

    public func pullPlanar(
        maxFrames: UInt32,
        deviceQueued: UInt32 = 0,
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>
    ) -> UInt32 {
        guard let h = handle else { return 0 }
        return nya_audio_jitter_pull_planar(h, maxFrames, deviceQueued, outLeft, outRight)
    }
}
