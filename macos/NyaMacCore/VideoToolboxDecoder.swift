import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// Hardware video decoder backed by Apple VideoToolbox.
/// Implements & verifies H.264, HEVC (8-bit 4:2:0 and 10-bit HDR10), and AV1 hardware decode.
public final class VideoToolboxDecoder {
    public static let av1CodecType: CMVideoCodecType = 0x61763031 // 'av01'

    public struct Capabilities {
        public let hevc: Bool
        public let av1: Bool
        public let yuv444: Bool
        public let tenBit: Bool

        public var summary: String {
            var parts = ["H.264"]
            if hevc { parts.append("HEVC") }
            if av1 { parts.append("AV1") }
            if tenBit { parts.append("HDR10") }
            return "Apple VideoToolbox (" + parts.joined(separator: " / ") + ")"
        }
    }

    public static func probeCapabilities() -> Capabilities {
        let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let av1 = VTIsHardwareDecodeSupported(av1CodecType)
        // Only advertise codecs & chroma formats that are actually implemented and verified.
        return Capabilities(hevc: hevc, av1: av1, yuv444: false, tenBit: hevc || av1)
    }

    private let preferHardware: Bool
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var currentCodec: UInt32 = 0
    private var currentHdr: Bool = false
    private var frameCounter: Int64 = 0

    // Cached parameter sets for H.264 / HEVC / AV1
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var av1SeqInfo: Av1ObuParser.SequenceInfo?

    public var onFrameDecoded: ((CVPixelBuffer, Bool) -> Void)?
    public var onError: ((String) -> Void)?

    public init(preferHardware: Bool = true) {
        self.preferHardware = preferHardware
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
    }

    public func decode(payload: Data, codec: UInt32, chroma: UInt32, hdr: Bool) {
        if codec != currentCodec || hdr != currentHdr {
            invalidate()
            vps = nil; sps = nil; pps = nil; av1SeqInfo = nil
            currentCodec = codec
            currentHdr = hdr
        }

        // AV1 uses low-overhead OBU bitstreams (not Annex-B NAL units).
        if codec == 3 {
            if let seq = Av1ObuParser.extractSequenceHeader(from: payload) {
                if av1SeqInfo != seq || session == nil {
                    av1SeqInfo = seq
                    rebuildAv1Session(seq: seq, hdr: hdr)
                }
            }
            guard let session = session, let formatDesc = formatDesc, !payload.isEmpty else { return }
            submitSample(payload, formatDesc: formatDesc, session: session, hdr: hdr)
            return
        }

        let nals = AnnexBParser.splitNalUnits(payload)
        guard !nals.isEmpty else { return }

        var sliceNals: [AnnexBParser.NalUnit] = []
        var paramsChanged = false

        if codec == 1 { // H.264
            for nal in nals {
                guard let t = AnnexBParser.h264NalType(nal) else { continue }
                if t == 7 {
                    if sps != nal.data { sps = nal.data; paramsChanged = true }
                } else if t == 8 {
                    if pps != nal.data { pps = nal.data; paramsChanged = true }
                } else if t != 6 && t != 9 {
                    sliceNals.append(nal)
                }
            }
            if (paramsChanged || session == nil), let s = sps, let p = pps {
                rebuildH264Session(sps: s, pps: p)
            }
        } else if codec == 2 { // HEVC
            for nal in nals {
                guard let t = AnnexBParser.hevcNalType(nal) else { continue }
                if t == 32 {
                    if vps != nal.data { vps = nal.data; paramsChanged = true }
                } else if t == 33 {
                    if sps != nal.data { sps = nal.data; paramsChanged = true }
                } else if t == 34 {
                    if pps != nal.data { pps = nal.data; paramsChanged = true }
                } else if t < 32 {
                    sliceNals.append(nal)
                }
            }
            if (paramsChanged || session == nil), let v = vps, let s = sps, let p = pps {
                rebuildHevcSession(vps: v, sps: s, pps: p, hdr: hdr)
            }
        } else {
            onError?("Unsupported codec id: \(codec)")
            return
        }

        guard let session = session, let formatDesc = formatDesc, !sliceNals.isEmpty else { return }
        let avcc = AnnexBParser.toLengthPrefixed(sliceNals)
        submitSample(avcc, formatDesc: formatDesc, session: session, hdr: hdr)
    }

    private func rebuildH264Session(sps: Data, pps: Data) {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { sRaw in
            pps.withUnsafeBytes { pRaw in
                let ptrs = [
                    sRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    pRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                ]
                let sizes = [sps.count, pps.count]
                return ptrs.withUnsafeBufferPointer { pBuf in
                    sizes.withUnsafeBufferPointer { sBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pBuf.baseAddress!,
                            parameterSetSizes: sBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }
        guard status == noErr, let desc else {
            onError?("H264 format description failed: \(status)")
            return
        }
        createSession(formatDesc: desc, hdr: false)
    }

    private func rebuildHevcSession(vps: Data, sps: Data, pps: Data, hdr: Bool) {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vRaw in
            sps.withUnsafeBytes { sRaw in
                pps.withUnsafeBytes { pRaw in
                    let ptrs = [
                        vRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        sRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        pRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    return ptrs.withUnsafeBufferPointer { pBuf in
                        sizes.withUnsafeBufferPointer { sBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: pBuf.baseAddress!,
                                parameterSetSizes: sBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &desc
                            )
                        }
                    }
                }
            }
        }
        guard status == noErr, let desc else {
            onError?("HEVC format description failed: \(status)")
            return
        }
        createSession(formatDesc: desc, hdr: hdr)
    }

    private func rebuildAv1Session(seq: Av1ObuParser.SequenceInfo, hdr: Bool) {
        var desc: CMVideoFormatDescription?
        let atoms: [CFString: Any] = ["av1C" as CFString: seq.av1C]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms,
        ]
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: Self.av1CodecType,
            width: seq.width,
            height: seq.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            onError?("AV1 format description failed: \(status)")
            return
        }
        createSession(formatDesc: desc, hdr: hdr || seq.highBitdepth)
    }

    private func createSession(formatDesc: CMVideoFormatDescription, hdr: Bool) {
        invalidate()
        self.formatDesc = formatDesc

        let pixelFormat: OSType = hdr
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: preferHardware,
        ]

        var s: VTDecompressionSession?
        var rc = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &s
        )
        if rc != noErr && !preferHardware {
            // Fall back to default VideoToolbox selection if a codec lacks a software decoder.
            rc = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: formatDesc,
                decoderSpecification: nil,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &s
            )
        }
        guard rc == noErr, let s else {
            onError?("VTDecompressionSessionCreate failed: \(rc)")
            return
        }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.session = s
    }

    private func submitSample(
        _ avcc: Data,
        formatDesc: CMVideoFormatDescription,
        session: VTDecompressionSession,
        hdr: Bool
    ) {
        var blockBuf: CMBlockBuffer?
        let len = avcc.count
        var rc = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard rc == kCMBlockBufferNoErr, let blockBuf else {
            onError?("CMBlockBufferCreate failed: \(rc)")
            return
        }
        rc = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuf,
                offsetIntoDestination: 0,
                dataLength: len
            )
        }
        guard rc == kCMBlockBufferNoErr else {
            onError?("CMBlockBufferReplaceDataBytes failed: \(rc)")
            return
        }

        frameCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 60),
            decodeTimeStamp: .invalid
        )
        var sampleBuf: CMSampleBuffer?
        var sampleSize = len
        rc = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard rc == noErr, let sampleBuf else {
            onError?("CMSampleBufferCreateReady failed: \(rc)")
            return
        }

        let decodeRc = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuf,
            flags: [],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            if status != noErr {
                self?.onError?("VTDecompression callback status: \(status)")
                return
            }
            guard let pixelBuffer = imageBuffer else { return }
            self?.onFrameDecoded?(pixelBuffer, hdr)
        }
        if decodeRc != noErr {
            onError?("VTDecompressionSessionDecodeFrame failed: \(decodeRc)")
        }
    }
}
