import Foundation
import AVFoundation
import AudioToolbox

/// 48 kHz stereo 10 ms (480 frames/packet) Opus codec backed by Apple's
/// native AudioToolbox (`kAudioFormatOpus`). Tested directly in `nya-mac-tests`.
public final class OpusCodec {
    public static let sampleRate: Double = 48_000
    public static let channels: UInt32 = 2
    public static let framesPerPacket: UInt32 = 480 // 10 ms @ 48 kHz (matches nya-media)

    public let pcmFormat: AVAudioFormat
    public let opusFormat: AVAudioFormat?
    private var decoder: AVAudioConverter?
    private var encoder: AVAudioConverter?

    public init() {
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: Self.channels,
            interleaved: false
        )!

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: Self.framesPerPacket,
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        if let opusFmt = AVAudioFormat(streamDescription: &asbd) {
            self.opusFormat = opusFmt
            self.decoder = AVAudioConverter(from: opusFmt, to: pcmFormat)
            self.encoder = AVAudioConverter(from: pcmFormat, to: opusFmt)
            self.encoder?.bitRate = 192_000
        } else {
            self.opusFormat = nil
        }
    }

    /// Infer the Opus packet frame count (at 48 kHz) from the RFC 6716 TOC byte,
    /// so we handle 2.5 / 5 / 10 / 20 / 40 / 60 ms packets automatically.
    public static func packetFrameCount(opusPacket: Data) -> UInt32 {
        guard let toc = opusPacket.first else { return framesPerPacket }
        let config = toc >> 3
        let singleFrameSamples: UInt32
        if config < 12 {
            // SILK-only NB/MB/WB: 10, 20, 40, 60 ms
            let durations: [UInt32] = [480, 960, 1920, 2880]
            singleFrameSamples = durations[Int(config % 4)]
        } else if config < 16 {
            // Hybrid SWB/FB: 10, 20 ms
            singleFrameSamples = (config % 2 == 0) ? 480 : 960
        } else {
            // CELT-only: 2.5, 5, 10, 20 ms
            let durations: [UInt32] = [120, 240, 480, 960]
            singleFrameSamples = durations[Int((config - 16) % 4)]
        }
        let code = toc & 0x03
        switch code {
        case 0: return singleFrameSamples
        case 1, 2: return singleFrameSamples * 2
        case 3:
            let count = opusPacket.count >= 2 ? UInt32(opusPacket[1] & 0x3F) : 1
            return singleFrameSamples * max(1, count)
        default:
            return framesPerPacket
        }
    }

    /// Decode a raw Opus packet into a float32 stereo PCM buffer.
    public func decode(opusPacket: Data) -> AVAudioPCMBuffer? {
        guard !opusPacket.isEmpty, let opusFmt = opusFormat else { return nil }
        let pktFrames = Self.packetFrameCount(opusPacket: opusPacket)

        // Rebuild decoder if the incoming packet duration changed (e.g. 10ms vs 20ms).
        if decoder == nil || decoder!.inputFormat.streamDescription.pointee.mFramesPerPacket != pktFrames {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Self.sampleRate,
                mFormatID: kAudioFormatOpus,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: pktFrames,
                mBytesPerFrame: 0,
                mChannelsPerFrame: Self.channels,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            if let dynFmt = AVAudioFormat(streamDescription: &asbd),
               let conv = AVAudioConverter(from: dynFmt, to: pcmFormat) {
                self.decoder = conv
            }
        }
        guard let conv = decoder else { return nil }
        let inFmt = conv.inputFormat

        let compressed = AVAudioCompressedBuffer(
            format: inFmt,
            packetCapacity: 1,
            maximumPacketSize: max(opusPacket.count, 1275)
        )
        compressed.packetCount = 1
        compressed.byteLength = UInt32(opusPacket.count)
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: pktFrames,
            mDataByteSize: UInt32(opusPacket.count)
        )
        opusPacket.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(compressed.data, src, opusPacket.count)
            }
        }

        guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: pktFrames) else {
            return nil
        }
        var delivered = false
        var err: NSError?
        let status = conv.convert(to: pcmBuf, error: &err) { _, outStatus in
            if delivered {
                outStatus.pointee = .noDataNow
                return nil
            }
            delivered = true
            outStatus.pointee = .haveData
            return compressed
        }
        if status == .error || err != nil || pcmBuf.frameLength == 0 {
            if let err {
                NSLog("[NyaAudio] Opus decode error: %@", err.localizedDescription)
            }
            return nil
        }
        let _ = opusFmt
        return pcmBuf
    }

    /// Encode a float32 stereo PCM buffer (480 frames = 10ms) into an Opus packet.
    public func encode(pcmBuffer: AVAudioPCMBuffer) -> Data? {
        guard let enc = encoder, let opusFmt = opusFormat else { return nil }
        let compressed = AVAudioCompressedBuffer(format: opusFmt, packetCapacity: 1, maximumPacketSize: 1275)
        var delivered = false
        var err: NSError?
        let status = enc.convert(to: compressed, error: &err) { _, outStatus in
            if delivered {
                outStatus.pointee = .noDataNow
                return nil
            }
            delivered = true
            outStatus.pointee = .haveData
            return pcmBuffer
        }
        if status == .error || err != nil || compressed.byteLength == 0 {
            return nil
        }
        return Data(bytes: compressed.data, count: Int(compressed.byteLength))
    }
}
