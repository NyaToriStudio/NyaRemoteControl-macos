import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreVideo
import NyaMacCore

func expect(_ cond: Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
    if !cond {
        fputs("FAIL [\(file):\(line)] \(msg)\n", stderr)
        exit(1)
    }
}

// 1. KeyMap bidirectional & Cmd/Ctrl swap
expect(KeyMap.macToScancode(0x00) == Scancode(0x1E), "A -> 0x1E")
expect(KeyMap.macToScancode(0x37) == Scancode(0x5B, extended: true), "Left Cmd -> Left Win")
expect(KeyMap.macToScancode(0x3B) == Scancode(0x1D), "Left Ctrl -> Left Ctrl")
expect(KeyMap.macToScancode(0x37, swapCmdCtrl: true) == Scancode(0x1D), "Swap: Left Cmd -> Left Ctrl")
expect(KeyMap.macToScancode(0x3B, swapCmdCtrl: true) == Scancode(0x5B, extended: true), "Swap: Left Ctrl -> Left Win")
expect(KeyMap.scancodeToMac(Scancode(0x1E)) == 0x00, "Reverse: 0x1E -> A")
expect(KeyMap.scancodeToMac(Scancode(0x5B, extended: true)) == 0x37, "Reverse: Left Win -> Left Cmd")
expect(KeyMap.scancodeToMac(Scancode(0x1D), swapCmdCtrl: true) == 0x37, "Reverse Swap: Left Ctrl -> Left Cmd")
print("PASS testKeyMapPhysicalAndSwap")

// 2. CF_DIB 32-bit BGRA roundtrip
let rgba = Data([
    255, 0, 0, 255,    0, 255, 0, 255,
    0, 0, 255, 255,    255, 255, 255, 128,
])
let img = DibCodec.RgbaImage(width: 2, height: 2, rgba: rgba)
let dib = DibCodec.encodeDib(from: img)
expect(dib != nil && dib!.count == 56, "DIB header + 2x2 BGRA = 56 bytes")
expect(DibCodec.decodeDib(dib!) == img, "DIB roundtrip matches RGBA")

// 2b. Win32 GDI 32-bit BI_RGB with all-zero rgbReserved alpha -> promoted to opaque 255
do {
    var gdiDib = dib!
    for i in stride(from: 43, to: 56, by: 4) {
        gdiDib[i] = 0
    }
    let decodedGdi = DibCodec.decodeDib(gdiDib)
    expect(decodedGdi != nil, "GDI 32-bpp DIB decoded")
    expect(decodedGdi!.rgba[3] == 255 && decodedGdi!.rgba[7] == 255 && decodedGdi!.rgba[11] == 255 && decodedGdi!.rgba[15] == 255,
           "All-zero GDI 32-bpp alpha promoted to opaque 255")
    expect(decodedGdi!.rgba[0] == 255 && decodedGdi!.rgba[1] == 0 && decodedGdi!.rgba[2] == 0,
           "GDI 32-bpp RGB channels preserved")

    // BI_BITFIELDS (compression=3) 40-byte header + 12-byte RGB masks (no alpha mask)
    var bf = Data()
    func putU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bf.append(contentsOf: $0) } }
    func putI32(_ v: Int32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bf.append(contentsOf: $0) } }
    func putU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bf.append(contentsOf: $0) } }
    putU32(40); putI32(1); putI32(-1); putU16(1); putU16(32); putU32(3); putU32(4)
    putI32(0); putI32(0); putU32(0); putU32(0)
    putU32(0x00FF_0000); putU32(0x0000_FF00); putU32(0x0000_00FF)
    bf.append(contentsOf: [0x10, 0x20, 0x30, 0x00]) // B=0x10, G=0x20, R=0x30, X=0
    let decodedBf = DibCodec.decodeDib(bf)
    expect(decodedBf?.rgba == Data([0x30, 0x20, 0x10, 0xFF]), "BI_BITFIELDS 32-bpp XRGB decoded as opaque RGBA")

    // Auto-downscaling in DibCodec.extractRgba when exceeding maxPixelBytes
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    if let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
       let cg = ctx.makeImage() {
        let downscaled = DibCodec.extractRgba(from: cg, maxPixelBytes: 16 * 16 * 4)
        expect(downscaled != nil && downscaled!.width <= 16 && downscaled!.height <= 16,
               "Oversized CGImage downscaled within maxPixelBytes cap")
    }
}
print("PASS testDibCodecRoundTrip")

// 3. Annex-B NAL split & AVCC length-prefix
let stream = Data([
    0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F,
    0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C,
    0x00, 0x00, 0x00, 0x01, 0x65, 0x88,
])
let nals = AnnexBParser.splitNalUnits(stream)
expect(nals.count == 3, "3 NAL units")
expect(AnnexBParser.h264NalType(nals[0]) == 7, "SPS")
expect(AnnexBParser.h264NalType(nals[1]) == 8, "PPS")
expect(AnnexBParser.h264NalType(nals[2]) == 5, "IDR")
expect(AnnexBParser.toLengthPrefixed([nals[2]]) == Data([0x00, 0x00, 0x00, 0x02, 0x65, 0x88]), "AVCC length-prefix")
print("PASS testAnnexBParserSplitsAndLengthPrefixes")

// 4. Swift -> Rust C FFI roundtrip
let tmp = NSTemporaryDirectory() + "nya-swift-ffi-\(ProcessInfo.processInfo.processIdentifier)"
defer { try? FileManager.default.removeItem(atPath: tmp) }
let app = NyaAppClient(dataDir: tmp, decodeSummary: "VideoToolbox HEVC/H264")
let resp = app.call(cmd: "state", argsJson: "null")
expect(resp.contains("\"platform\":\"macos\""), "FFI state reports platform=macos")
expect(resp.contains("\"update\":{"), "FFI state includes structured update object")
expect(resp.contains("\"ok\":true"), "FFI state ok=true")
expect(app.pollEvent(timeoutMs: 10) == nil, "FFI pollEvent times out cleanly when idle")
expect(!NyaAppClient.isUpdateInProgress(), "No update lock should be active during unit tests")
print("PASS testRustAppFfiRoundTrip")

// 5. Real VideoToolbox H.264 & HEVC encode -> Annex-B -> VideoToolboxDecoder decode test
func verifyVideoToolboxRoundTrip(codecType: CMVideoCodecType, nyaCodecId: UInt32, label: String) {
    let width: Int32 = 320
    let height: Int32 = 180
    var encSession: VTCompressionSession?
    let encRc = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: width,
        height: height,
        codecType: codecType,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &encSession
    )
    expect(encRc == noErr && encSession != nil, "\(label) VTCompressionSessionCreate failed: \(encRc)")
    let enc = encSession!
    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTCompressionSessionPrepareToEncodeFrames(enc)

    var pb: CVPixelBuffer?
    let pbRc = CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
    expect(pbRc == kCVReturnSuccess && pb != nil, "\(label) CVPixelBufferCreate failed")

    var encodedAnnexB = Data()
    let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
    let semEnc = DispatchSemaphore(value: 0)
    VTCompressionSessionEncodeFrame(
        enc,
        imageBuffer: pb!,
        presentationTimeStamp: CMTime(value: 1, timescale: 60),
        duration: CMTime(value: 1, timescale: 60),
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
        infoFlagsOut: nil
    ) { status, _, sampleBuf in
        defer { semEnc.signal() }
        guard status == noErr, let sb = sampleBuf, let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
        if codecType == kCMVideoCodecType_HEVC {
            for i in 0..<3 {
                var p: UnsafePointer<UInt8>?; var l = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &l, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr = p {
                    encodedAnnexB.append(contentsOf: startCode)
                    encodedAnnexB.append(ptr, count: l)
                }
            }
        } else {
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?; var l = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &l, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr = p {
                    encodedAnnexB.append(contentsOf: startCode)
                    encodedAnnexB.append(ptr, count: l)
                }
            }
        }
        if let block = CMSampleBufferGetDataBuffer(sb) {
            var total = 0; var ptr: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr, let base = ptr {
                var off = 0
                while off + 4 <= total {
                    var be: UInt32 = 0
                    memcpy(&be, base.advanced(by: off), 4)
                    let n = Int(UInt32(bigEndian: be))
                    off += 4
                    if n > 0 && off + n <= total {
                        encodedAnnexB.append(contentsOf: startCode)
                        encodedAnnexB.append(UnsafeRawPointer(base.advanced(by: off)).assumingMemoryBound(to: UInt8.self), count: n)
                        off += n
                    }
                }
            }
        }
    }
    VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
    _ = semEnc.wait(timeout: .now() + 3)
    VTCompressionSessionInvalidate(enc)
    expect(!encodedAnnexB.isEmpty, "\(label) encoded Annex-B should not be empty")

    let decoder = VideoToolboxDecoder()
    var decodedW = 0
    var decodedH = 0
    var decodeErr: String? = nil
    decoder.onError = { decodeErr = $0 }
    decoder.onFrameDecoded = { outPb, _ in
        decodedW = CVPixelBufferGetWidth(outPb)
        decodedH = CVPixelBufferGetHeight(outPb)
    }
    decoder.decode(payload: encodedAnnexB, codec: nyaCodecId, chroma: 1, hdr: false)
    expect(decodeErr == nil, "\(label) decoder error: \(decodeErr ?? "")")
    expect(decodedW == Int(width) && decodedH == Int(height), "\(label) decoded \(decodedW)x\(decodedH) expected \(width)x\(height)")
    print("PASS testVideoToolboxRoundTrip(\(label)): \(decodedW)x\(decodedH)")
}

verifyVideoToolboxRoundTrip(codecType: kCMVideoCodecType_H264, nyaCodecId: 1, label: "H264")
verifyVideoToolboxRoundTrip(codecType: kCMVideoCodecType_HEVC, nyaCodecId: 2, label: "HEVC")

// 6. Real 48 kHz stereo 10 ms (480-frame) Opus encode -> decode roundtrip via AudioToolbox
func verifyOpus10msRoundTrip() {
    let codec = OpusCodec()
    expect(codec.opusFormat != nil, "Opus AVAudioFormat should be supported on macOS")

    // Feed 5 x 10ms frames of a 440 Hz sine wave (Opus has ~2.5-6.5ms algorithmic delay)
    var maxPeak: Float = 0
    var decodedFramesTotal: UInt32 = 0
    for f in 0..<6 {
        let pcm = AVAudioPCMBuffer(pcmFormat: codec.pcmFormat, frameCapacity: OpusCodec.framesPerPacket)!
        pcm.frameLength = OpusCodec.framesPerPacket
        let l = pcm.floatChannelData![0]
        let r = pcm.floatChannelData![1]
        for i in 0..<Int(OpusCodec.framesPerPacket) {
            let t = Double(f * Int(OpusCodec.framesPerPacket) + i) / OpusCodec.sampleRate
            let sample = Float(sin(2.0 * Double.pi * 440.0 * t) * 0.5)
            l[i] = sample
            r[i] = sample
        }
        guard let pkt = codec.encode(pcmBuffer: pcm) else {
            expect(false, "Opus 10ms encode returned nil at frame \(f)")
            return
        }
        let detected = OpusCodec.packetFrameCount(opusPacket: pkt)
        expect(detected == 480, "Expected 480 frames/packet from TOC, got \(detected)")
        guard let outPcm = codec.decode(opusPacket: pkt) else {
            expect(false, "Opus 10ms decode returned nil at frame \(f)")
            return
        }
        decodedFramesTotal += outPcm.frameLength
        let outL = outPcm.floatChannelData![0]
        for i in 0..<Int(outPcm.frameLength) {
            maxPeak = max(maxPeak, abs(outL[i]))
        }
    }
    expect(decodedFramesTotal >= 5 * 480, "Expected at least 2400 decoded frames (allowing 120-sample Opus pre-skip), got \(decodedFramesTotal)")
    expect(maxPeak > 0.1, "Decoded PCM peak \(maxPeak) too low (expected audible sine wave)")
    print(String(format: "PASS testOpus10msRoundTrip: %u frames, peak=%.3f", decodedFramesTotal, maxPeak))
}

verifyOpus10msRoundTrip()

// 8. AV1 OBU Sequence Header parser + real VideoToolbox AV1 session creation
do {
    // Minimal valid AV1 OBU_SEQUENCE_HEADER:
    // header=0x0A (obu_type=1, has_size=1), size=10
    // seq_profile=0 (3b), still_picture=0 (1b), reduced_still_picture_header=1 (1b),
    // seq_level_idx_0=8 (5b -> level 4.0), frame_width_bits_minus_1=10 (4b -> 11b),
    // frame_height_bits_minus_1=10 (4b -> 11b), max_frame_width_minus_1=1919 (11b),
    // max_frame_height_minus_1=1079 (11b), superblock/filter/intra=000 (3b),
    // superres/cdef/restoration=000 (3b), high_bitdepth=0 (1b), mono=0 (1b),
    // color_desc_present=0 (1b), color_range=0 (1b), chroma_sample_pos=00 (2b),
    // film_grain=0 (1b), trailing_one=1 (1b) + zero padding -> 54 bits = 7 bytes.
    func packBits(_ items: [(UInt32, Int)]) -> [UInt8] {
        var bits: [UInt8] = []
        for (val, count) in items {
            for i in stride(from: count - 1, through: 0, by: -1) {
                bits.append(UInt8((val >> i) & 1))
            }
        }
        while bits.count % 8 != 0 { bits.append(0) }
        var out: [UInt8] = []
        for i in stride(from: 0, to: bits.count, by: 8) {
            var b: UInt8 = 0
            for j in 0..<8 { b = (b << 1) | bits[i + j] }
            out.append(b)
        }
        return out
    }

    // Spec-conformant AV1 video OBU_SEQUENCE_HEADER (still_picture=0, reduced_still_picture_header=0, 1920x1080 Main 8-bit 4:2:0)
    let seqPayload = packBits([
        (0, 3),    // seq_profile = 0 (Main)
        (0, 1),    // still_picture = 0
        (0, 1),    // reduced_still_picture_header = 0
        (0, 1),    // timing_info_present_flag = 0
        (0, 1),    // initial_display_delay_present_flag = 0
        (0, 5),    // operating_points_cnt_minus_1 = 0 (1 operating point)
        (0, 12),   // operating_point_idc[0] = 0
        (8, 5),    // seq_level_idx[0] = 8 (4.0)
        (0, 1),    // seq_tier[0] = 0 (present because level > 7)
        (10, 4),   // frame_width_bits_minus_1 = 10 (11 bits)
        (10, 4),   // frame_height_bits_minus_1 = 10 (11 bits)
        (1919, 11),// max_frame_width_minus_1 = 1919 -> 1920
        (1079, 11),// max_frame_height_minus_1 = 1079 -> 1080
        (0, 1),    // frame_id_numbers_present_flag = 0
        (0, 1),    // use_128x128_superblock = 0
        (0, 1),    // enable_filter_intra = 0
        (0, 1),    // enable_intra_edge_filter = 0
        (0, 1),    // enable_interintra_compound = 0
        (0, 1),    // enable_masked_compound = 0
        (0, 1),    // enable_warped_motion = 0
        (0, 1),    // enable_dual_filter = 0
        (0, 1),    // enable_order_hint = 0
        (1, 1),    // seq_choose_screen_content_tools = 1
        (1, 1),    // seq_choose_integer_mv = 1
        (0, 1),    // enable_superres = 0
        (1, 1),    // enable_cdef = 1
        (0, 1),    // enable_restoration = 0
        (0, 1),    // high_bitdepth = 0 (8-bit)
        (0, 1),    // monochrome = 0
        (0, 1),    // color_description_present = 0
        (0, 1),    // color_range = 0
        (0, 2),    // chroma_sample_position = 0
        (0, 1),    // separate_uv_delta_q = 0
        (0, 1),    // film_grain_params_present = 0
        (1, 1),    // trailing_one_bit
    ])
    var obu = Data([0x0A, UInt8(seqPayload.count)])
    obu.append(contentsOf: seqPayload)

    guard let info = Av1ObuParser.extractSequenceHeader(from: obu) else {
        expect(false, "Av1ObuParser failed to parse valid sequence header")
        exit(1)
    }
    expect(info.width == 1920 && info.height == 1080, "Expected 1920x1080, got \(info.width)x\(info.height)")
    expect(info.seqProfile == 0 && info.seqLevelIdx0 == 8, "Unexpected AV1 profile/level")
    expect(info.av1C.count == 4 + obu.count && info.av1C[0] == 0x81, "Invalid av1C box")

    let caps = VideoToolboxDecoder.probeCapabilities()
    if caps.av1 {
        var desc: CMVideoFormatDescription?
        let atoms: [CFString: Any] = ["av1C" as CFString: info.av1C]
        let ext: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms]
        let st = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: VideoToolboxDecoder.av1CodecType,
            width: info.width,
            height: info.height,
            extensions: ext as CFDictionary,
            formatDescriptionOut: &desc
        )
        expect(st == noErr && desc != nil, "CMVideoFormatDescriptionCreate('av01') failed: \(st)")
        var vt: VTDecompressionSession?
        let vtSt = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc!,
            decoderSpecification: [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey: true,
            ] as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &vt
        )
        expect(vtSt == noErr && vt != nil, "VTDecompressionSessionCreate(AV1) failed: \(vtSt)")
        if let vt { VTDecompressionSessionInvalidate(vt) }
        print("PASS testAv1ObuParserAndVideoToolboxSession: \(info.width)x\(info.height), hwAV1=true")
    } else {
        print("PASS testAv1ObuParser: \(info.width)x\(info.height), hwAV1=false (CPU has no AV1 HW)")
    }
}

// 9. Adaptive audio jitter buffer FFI (pre-roll, dedup, and soft-limiting)
do {
    let jb = NyaAudioJitterBuffer()
    let n = 480
    var inL = [Float](repeating: 1.5, count: n)
    var inR = [Float](repeating: -1.5, count: n)
    var outL = [Float](repeating: 0, count: n)
    var outR = [Float](repeating: 0, count: n)

    // First packet (< 30ms initial target) should buffer without outputting yet
    expect(jb.pushPlanar(seq: 1, senderTsUs: 10_000, left: &inL, right: &inR, frames: UInt32(n)), "seq 1 accepted")
    expect(!jb.pushPlanar(seq: 1, senderTsUs: 10_000, left: &inL, right: &inR, frames: UInt32(n)), "duplicate seq 1 rejected")
    expect(jb.pullPlanar(maxFrames: UInt32(n), deviceQueued: 0, outLeft: &outL, outRight: &outR) == 0, "pre-roll holds until target buffered")

    // Push enough packets to reach >= 30ms initial target
    expect(jb.pushPlanar(seq: 2, senderTsUs: 20_000, left: &inL, right: &inR, frames: UInt32(n)), "seq 2 accepted")
    expect(jb.pushPlanar(seq: 3, senderTsUs: 30_000, left: &inL, right: &inR, frames: UInt32(n)), "seq 3 accepted")
    let pulled = jb.pullPlanar(maxFrames: UInt32(n), deviceQueued: 0, outLeft: &outL, outRight: &outR)
    expect(pulled == UInt32(n), "Expected \(n) frames pulled after pre-roll, got \(pulled)")
    expect(outL[0] > 0.95 && outL[0] <= 1.0, "Expected soft-limited positive peak in (0.95, 1.0], got \(outL[0])")
    expect(outR[0] < -0.95 && outR[0] >= -1.0, "Expected soft-limited negative peak in [-1.0, -0.95), got \(outR[0])")
    print("PASS testAudioJitterBufferFfi: pulled=\(pulled), limited=\(String(format: "%.4f", outL[0]))")
}

// 10. Per-host settings persistence via NyaAppClient FFI + VideoToolboxDecoder(preferHardware: false)
do {
    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("nya-swift-settings-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.removeItem(at: tmpDir)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let app = NyaAppClient(dataDir: tmpDir.path, decodeSummary: "Apple VideoToolbox")
    let fp = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
    _ = app.call(
        cmd: "record_connected",
        argsJson: #"{"address":"10.0.1.5:47100","server_name":"OfficePC","fingerprint":"\#(fp)"}"#
    )

    let effRaw = app.call(
        cmd: "effective_settings",
        argsJson: #"{"address":"10.0.1.5:47100","fingerprint":"\#(fp)"}"#
    )
    let effRoot = try JSONSerialization.jsonObject(with: Data(effRaw.utf8)) as! [String: Any]
    let effData = effRoot["data"] as! [String: Any]
    var settings = effData["settings"] as! [String: Any]
    expect(settings["grab_keyboard"] as? Bool == true, "Default grab_keyboard should be true")
    expect(settings["local_ime"] as? Bool == false, "Default local_ime should be false")

    settings["grab_keyboard"] = false
    settings["mic"] = true
    settings["local_ime"] = true
    settings["hide_toolbar_handle"] = true
    settings["invert_scroll"] = true

    let saveReq = try JSONSerialization.data(withJSONObject: [
        "address": "10.0.1.99:47100",
        "fingerprint": fp,
        "defaults": settings,
    ])
    _ = app.call(cmd: "save_defaults", argsJson: String(data: saveReq, encoding: .utf8)!)

    let effRaw2 = app.call(
        cmd: "effective_settings",
        argsJson: #"{"address":"10.0.1.5:47100"}"#
    )
    let effRoot2 = try JSONSerialization.jsonObject(with: Data(effRaw2.utf8)) as! [String: Any]
    let settings2 = (effRoot2["data"] as! [String: Any])["settings"] as! [String: Any]
    expect(settings2["grab_keyboard"] as? Bool == false, "Persisted grab_keyboard should be false")
    expect(settings2["mic"] as? Bool == true, "Persisted mic should be true")
    expect(settings2["local_ime"] as? Bool == true, "Persisted local_ime should be true")
    expect(settings2["hide_toolbar_handle"] as? Bool == true, "Persisted hide_toolbar_handle should be true")
    expect(settings2["invert_scroll"] as? Bool == true, "Persisted invert_scroll should be true")

    let swDec = VideoToolboxDecoder(preferHardware: false)
    swDec.invalidate()
    print("PASS testPerHostSettingsFfiAndSoftwareDecoderInit")
}

print("All 10 Swift NyaMacCore tests passed.")
