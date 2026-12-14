import Foundation
import AVFoundation
import AudioToolbox
import NyaMacCore

/// Low-latency audio playback & microphone capture using AVAudioEngine +
/// pull-mode `AVAudioSourceNode` backed by the Rust `nya-jitter` adaptive
/// jitter buffer (20–80 ms depth, ±0.5% clock-drift resampling, anti-click
/// micro-fades, and soft-limiting) + 10 ms (480-frame) `OpusCodec`.
final class AudioEngine {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode!
    private let codec = OpusCodec()
    private let jitter = NyaAudioJitterBuffer()
    private var isPlaying = false
    private var micActive = false
    private var micEncoder: AVAudioConverter?
    private let decodeLock = NSLock()
    private var lastSeq: UInt32?
    private var loggedFirstAudio = false
    private var configObserver: NSObjectProtocol?

    /// Mute / unmute remote audio playback (read atomically on render thread via lock-free Bool).
    private var _isMuted: Bool = false
    var isMuted: Bool {
        get { _isMuted }
        set { _isMuted = newValue }
    }

    init() {
        let fmt = codec.pcmFormat
        sourceNode = AVAudioSourceNode(format: fmt) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let nFrames = Int(frameCount)
            guard abl.count >= 2,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            guard let self else {
                memset(outL, 0, nFrames * MemoryLayout<Float>.size)
                memset(outR, 0, nFrames * MemoryLayout<Float>.size)
                return noErr
            }

            let pulled = Int(self.jitter.pullPlanar(
                maxFrames: frameCount,
                deviceQueued: 0,
                outLeft: outL,
                outRight: outR
            ))

            if self._isMuted {
                memset(outL, 0, nFrames * MemoryLayout<Float>.size)
                memset(outR, 0, nFrames * MemoryLayout<Float>.size)
                return noErr
            }

            if pulled < nFrames {
                // Smoothly fade out the last few samples before silence on a partial underrun.
                if pulled > 0 {
                    let fade = min(pulled, 32)
                    let start = pulled - fade
                    for i in 0..<fade {
                        let g = Float(fade - 1 - i) / Float(fade)
                        outL[start + i] *= g
                        outR[start + i] *= g
                    }
                }
                let rem = nFrames - pulled
                memset(outL.advanced(by: pulled), 0, rem * MemoryLayout<Float>.size)
                memset(outR.advanced(by: pulled), 0, rem * MemoryLayout<Float>.size)
            }
            return noErr
        }

        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: fmt)
        engine.mainMixerNode.outputVolume = 1.0

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.isPlaying else { return }
            if !self.engine.isRunning {
                try? self.engine.start()
            }
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func startPlayback() {
        guard !isPlaying else { return }
        decodeLock.lock()
        jitter.reset()
        lastSeq = nil
        loggedFirstAudio = false
        decodeLock.unlock()
        do {
            try engine.start()
            isPlaying = true
        } catch {
            NSLog("[NyaAudio] AudioEngine start error: %@", error.localizedDescription)
        }
    }

    func stop() {
        stopMicrophone()
        if isPlaying {
            engine.stop()
            isPlaying = false
        }
        decodeLock.lock()
        jitter.reset()
        lastSeq = nil
        loggedFirstAudio = false
        decodeLock.unlock()
    }

    /// Decode a raw `nya` audio datagram (`u8 type | u32 seq | u64 ts_us | Opus`)
    /// and push planar PCM into the adaptive jitter buffer.
    func enqueueDatagram(_ datagram: Data) {
        guard isPlaying, datagram.count > 13 else { return }

        // Parse little-endian seq (bytes 1..5) and capture_ts_us (bytes 5..13) safely.
        var seqLE: UInt32 = 0
        var tsLE: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &seqLE) { dst in
            datagram.copyBytes(to: dst, from: 1..<5)
        }
        _ = withUnsafeMutableBytes(of: &tsLE) { dst in
            datagram.copyBytes(to: dst, from: 5..<13)
        }
        let seq = UInt32(littleEndian: seqLE)
        let senderTsUs = UInt64(littleEndian: tsLE)

        decodeLock.lock()
        // Reject late or duplicate packets BEFORE decoding so out-of-order datagrams
        // never corrupt the stateful Opus decoder (mirrors nya-jitter RESTART_BEHIND = 50).
        if let prev = lastSeq {
            let d = seq &- prev
            if d == 0 || (d > UInt32.max / 2 && (0 &- d) <= 50) {
                decodeLock.unlock()
                return
            }
        }
        lastSeq = seq

        let opusPayload = datagram.subdata(in: 13..<datagram.count)
        guard let pcmBuf = codec.decode(opusPacket: opusPayload),
              let chData = pcmBuf.floatChannelData,
              pcmBuf.frameLength > 0 else {
            decodeLock.unlock()
            return
        }

        if !loggedFirstAudio {
            loggedFirstAudio = true
            NSLog("[NyaAudio] first audio packet decoded: %u frames (%d bytes Opus, seq=%u)",
                  pcmBuf.frameLength, opusPayload.count, seq)
        }

        let left = chData[0]
        let right = pcmBuf.format.channelCount > 1 ? chData[1] : chData[0]
        jitter.pushPlanar(
            seq: seq,
            senderTsUs: senderTsUs,
            left: left,
            right: right,
            frames: pcmBuf.frameLength
        )
        decodeLock.unlock()

        if !engine.isRunning {
            try? engine.start()
        }
    }

    func startMicrophone(onOpusPacket: @escaping (Data, UInt64) -> Void) {
        guard !micActive, let opusFmt = codec.opusFormat else { return }
        let inputNode = engine.inputNode
        let hwFmt = inputNode.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0,
              let toOpus = AVAudioConverter(from: hwFmt, to: opusFmt) else { return }
        toOpus.bitRate = 64_000
        self.micEncoder = toOpus

        inputNode.installTap(onBus: 0, bufferSize: OpusCodec.framesPerPacket, format: hwFmt) { [weak self] buffer, _ in
            guard let self, let enc = self.micEncoder, let fmt = self.codec.opusFormat else { return }
            let compressed = AVAudioCompressedBuffer(format: fmt, packetCapacity: 1, maximumPacketSize: 1275)
            var delivered = false
            var err: NSError?
            enc.convert(to: compressed, error: &err) { _, outStatus in
                if delivered {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                delivered = true
                outStatus.pointee = .haveData
                return buffer
            }
            if err == nil && compressed.byteLength > 0 {
                let data = Data(bytes: compressed.data, count: Int(compressed.byteLength))
                let tsUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
                onOpusPacket(data, tsUs)
            }
        }
        if !engine.isRunning {
            try? engine.start()
        }
        micActive = true
    }

    func stopMicrophone() {
        guard micActive else { return }
        engine.inputNode.removeTap(onBus: 0)
        micActive = false
    }
}
