import Foundation

/// Binary Unix domain socket bridge between `nya-host-agent` and `nya-host-daemon`.
/// Framing: `[u8 tag][u32 LE len][payload]`.
final class DaemonBridge {
    private let socketPath: String
    private var fd: Int32 = -1
    private let writeLock = NSLock()
    private var running = false

    var onConnected: (() -> Void)?
    var onStartCapture: (([String: Any]) -> Void)?
    var onStopCapture: (([String: Any]) -> Void)?
    var onForceKeyframe: (([String: Any]) -> Void)?
    var onInputEvent: (([String: Any]) -> Void)?
    var onSetBitrate: (([String: Any]) -> Void)?
    var onDisplaySetup: (([String: Any]) -> Void)?
    var onSetClipboardText: ((String) -> Void)?
    var onSetClipboardImageDib: ((Data) -> Void)?
    /// `(offerIdOrNil, paths)`
    var onSetClipboardFiles: ((UInt64?, [String]) -> Void)?
    var onPasteReady: ((UInt64, Bool) -> Void)?
    var onMicOpus: ((UInt64, Data) -> Void)?
    var onHostConfig: (([String: Any]) -> Void)?
    var onMountWebDav: (([String: Any]) -> Void)?

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func start() {
        running = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        running = false
        closeFd()
    }

    /// Extended V2 video frame packet (tag 1):
    /// `[u8 magic=0xFE][u8 slot][u16 w][u16 h][u8 codec][u8 chroma][u16 flags][u64 tsUs][u32 capUs][u32 encUs][payload]` (26-byte header)
    func sendVideoFrame(
        slot: UInt8,
        width: UInt16,
        height: UInt16,
        codec: UInt8,
        chroma: UInt8,
        flags: UInt16,
        tsUs: UInt64,
        captureUs: UInt32,
        encodeUs: UInt32,
        payloadBytes: Data
    ) {
        var payload = Data(capacity: 26 + payloadBytes.count)
        payload.append(0xFE) // V2 header marker
        payload.append(slot)
        payload.appendLE(width)
        payload.appendLE(height)
        payload.append(codec)
        payload.append(chroma)
        payload.appendLE(flags)
        payload.appendLE(tsUs)
        payload.appendLE(captureUs)
        payload.appendLE(encodeUs)
        payload.append(payloadBytes)
        sendPacket(tag: 1, payload: payload)
    }

    func sendAudioOpus(tsUs: UInt64, opus: Data) {
        var payload = Data(capacity: 8 + opus.count)
        payload.appendLE(tsUs)
        payload.append(opus)
        sendPacket(tag: 2, payload: payload)
    }

    func sendDisplaysJson(_ displays: [[String: Any]]) {
        if let data = try? JSONSerialization.data(withJSONObject: displays) {
            sendPacket(tag: 3, payload: data)
        }
    }

    func sendCursorShape(id: UInt32, width: UInt16, height: UInt16, hotX: Int16, hotY: Int16, rgba: Data) {
        var payload = Data(capacity: 12 + rgba.count)
        payload.appendLE(id)
        payload.appendLE(width)
        payload.appendLE(height)
        payload.appendLE(hotX)
        payload.appendLE(hotY)
        payload.append(rgba)
        sendPacket(tag: 4, payload: payload)
    }

    func sendCursorState(shapeId: UInt32, visible: Bool, x: Int32, y: Int32, slot: UInt32) {
        var payload = Data(capacity: 17)
        payload.appendLE(shapeId)
        payload.append(visible ? 1 : 0)
        payload.appendLE(x)
        payload.appendLE(y)
        payload.appendLE(slot)
        sendPacket(tag: 5, payload: payload)
    }

    func sendCaretState(visible: Bool, x: UInt32, y: UInt32, width: UInt32, height: UInt32, slot: UInt32) {
        var payload = Data(capacity: 21)
        payload.append(visible ? 1 : 0)
        payload.appendLE(x)
        payload.appendLE(y)
        payload.appendLE(width)
        payload.appendLE(height)
        payload.appendLE(slot)
        sendPacket(tag: 25, payload: payload)
    }

    func sendClipboardText(_ text: String) {
        if let d = text.data(using: .utf8) {
            sendPacket(tag: 6, payload: d)
        }
    }

    func sendClipboardImageDib(_ dib: Data) {
        sendPacket(tag: 7, payload: dib)
    }

    func sendClipboardFiles(_ paths: [String]) {
        if let d = try? JSONSerialization.data(withJSONObject: paths) {
            sendPacket(tag: 8, payload: d)
        }
    }

    func sendAgentHello(_ info: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: info) {
            sendPacket(tag: 9, payload: d)
        }
    }

    func sendPasteRequest(transferId: UInt64) {
        if let d = try? JSONSerialization.data(withJSONObject: ["transfer_id": transferId]) {
            sendPacket(tag: 19, payload: d)
        }
    }

    func sendMountStatus(mounted: Bool, mountPoint: String, message: String) {
        let obj: [String: Any] = [
            "mounted": mounted,
            "mount_point": mountPoint,
            "message": message,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: obj) {
            sendPacket(tag: 24, payload: d)
        }
    }

    private func sendPacket(tag: UInt8, payload: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard fd >= 0 else { return }
        var hdr = Data(capacity: 5)
        hdr.append(tag)
        hdr.appendLE(UInt32(payload.count))
        if !writeAll(fd, hdr) || !writeAll(fd, payload) {
            close(fd)
            fd = -1
        }
    }

    private func runLoop() {
        while running {
            guard let sock = connectSocket() else {
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            writeLock.lock()
            fd = sock
            writeLock.unlock()
            NSLog("nya-host-agent connected to daemon at %@", socketPath)
            onConnected?()

            while running {
                guard let hdr = readExact(sock, count: 5) else { break }
                let tag = hdr[0]
                var rawLen: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &rawLen) { dst in
                    hdr.copyBytes(to: dst, from: 1..<5)
                }
                let len = Int(UInt32(littleEndian: rawLen))
                if len > 64 * 1024 * 1024 { break }
                let body: Data
                if len > 0 {
                    guard let b = readExact(sock, count: len) else { break }
                    body = b
                } else {
                    body = Data()
                }

                switch tag {
                case 10: // START_CAPTURE
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    onStartCapture?(obj)
                case 11: // STOP_CAPTURE
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    onStopCapture?(obj)
                case 12: // FORCE_KEYFRAME
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    onForceKeyframe?(obj)
                case 13: // INPUT_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onInputEvent?(obj)
                    }
                case 14: // SET_BITRATE
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onSetBitrate?(obj)
                    }
                case 15: // DISPLAY_SETUP_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onDisplaySetup?(obj)
                    }
                case 16: // SET_CLIPBOARD_TEXT
                    if let str = String(data: body, encoding: .utf8) {
                        onSetClipboardText?(str)
                    }
                case 17: // SET_CLIPBOARD_IMAGE_DIB
                    onSetClipboardImageDib?(body)
                case 18: // SET_CLIPBOARD_FILES_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                       let paths = obj["paths"] as? [String] {
                        let offerId = (obj["offer_id"] as? NSNumber)?.uint64Value
                        onSetClipboardFiles?(offerId, paths)
                    }
                case 20: // MIC_OPUS
                    if body.count >= 8 {
                        var tsRaw: UInt64 = 0
                        _ = withUnsafeMutableBytes(of: &tsRaw) { dst in
                            body.copyBytes(to: dst, from: 0..<8)
                        }
                        onMicOpus?(UInt64(littleEndian: tsRaw), body.subdata(in: 8..<body.count))
                    }
                case 21: // HOST_CONFIG_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onHostConfig?(obj)
                    }
                case 22: // PASTE_READY_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        let tid = (obj["transfer_id"] as? NSNumber)?.uint64Value ?? 0
                        let ok = obj["ok"] as? Bool ?? false
                        onPasteReady?(tid, ok)
                    }
                case 23: // MOUNT_WEBDAV_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onMountWebDav?(obj)
                    }
                default:
                    break
                }
            }

            onStopCapture?([:])
            closeFd()
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func connectSocket() -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in
                raw.copyBytes(from: src.prefix(min(raw.count - 1, src.count)))
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(s, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            close(s)
            return nil
        }
        return s
    }

    private func closeFd() {
        writeLock.lock()
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        writeLock.unlock()
    }

    private func writeAll(_ sock: Int32, _ data: Data) -> Bool {
        var sent = 0
        let total = data.count
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while sent < total {
                let n = Darwin.write(sock, base.advanced(by: sent), total - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readExact(_ sock: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = Darwin.read(sock, &buf[got], count - got)
            if n <= 0 { return nil }
            got += n
        }
        return Data(buf)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
