import CoreGraphics
import Foundation

/// Minimal 32-bit BGRA CF_DIB (BITMAPINFOHEADER + bottom-up pixels) codec
/// for bidirectional clipboard image sync with Windows hosts.
public enum DibCodec {
    /// Keep uncompressed 32-bit DIB payloads comfortably below `MAX_IMAGE_BYTES` (64 MiB)
    /// and the `nya-host-agent` Unix socket 64 MiB frame cap, downscaling 6K/8K Retina captures.
    public static let maxDibPixelBytes = 60 * 1024 * 1024

    public struct RgbaImage: Equatable {
        public let width: Int
        public let height: Int
        /// Row-major top-down RGBA8888 bytes (`width * height * 4`).
        public let rgba: Data

        public init(width: Int, height: Int, rgba: Data) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }
    }

    /// Render a `CGImage` into straight-alpha top-down RGBA8888, proportionally downscaling
    /// ultra-high-resolution Retina captures if `width * height * 4` would exceed `maxPixelBytes`.
    public static func extractRgba(from cg: CGImage, maxPixelBytes: Int = maxDibPixelBytes) -> RgbaImage? {
        let srcW = cg.width
        let srcH = cg.height
        guard srcW > 0, srcH > 0, maxPixelBytes >= 4 else { return nil }

        var w = srcW
        var h = srcH
        let maxPixels = maxPixelBytes / 4
        if w * h > maxPixels {
            let scale = sqrt(Double(maxPixels) / Double(w * h))
            w = max(1, Int((Double(w) * scale).rounded(.down)))
            h = max(1, Int((Double(h) * scale).rounded(.down)))
        }

        let byteCount = w * h * 4
        var data = Data(count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

            // Unpremultiply translucent pixels so CF_DIB carries straight-alpha BGRA.
            let px = base.assumingMemoryBound(to: UInt8.self)
            for i in stride(from: 0, to: byteCount, by: 4) {
                let a = Int(px[i + 3])
                if a > 0 && a < 255 {
                    px[i + 0] = UInt8(min(255, (Int(px[i + 0]) * 255 + a / 2) / a))
                    px[i + 1] = UInt8(min(255, (Int(px[i + 1]) * 255 + a / 2) / a))
                    px[i + 2] = UInt8(min(255, (Int(px[i + 2]) * 255 + a / 2) / a))
                }
            }
            return true
        }
        return ok ? RgbaImage(width: w, height: h, rgba: data) : nil
    }

    public static func encodeDib(from img: RgbaImage) -> Data? {
        guard img.width > 0, img.height > 0, img.rgba.count == img.width * img.height * 4 else {
            return nil
        }
        let headerSize: UInt32 = 40
        let pixelBytes = img.width * img.height * 4
        var out = Data(capacity: Int(headerSize) + pixelBytes)
        out.appendLE(headerSize)
        out.appendLE(Int32(img.width))
        out.appendLE(Int32(img.height)) // positive = bottom-up
        out.appendLE(UInt16(1))         // planes
        out.appendLE(UInt16(32))        // bpp
        out.appendLE(UInt32(0))         // BI_RGB
        out.appendLE(UInt32(pixelBytes))
        out.appendLE(Int32(0))          // xPelsPerMeter
        out.appendLE(Int32(0))          // yPelsPerMeter
        out.appendLE(UInt32(0))         // clrUsed
        out.appendLE(UInt32(0))         // clrImportant

        img.rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var rowBuf = [UInt8](repeating: 0, count: img.width * 4)
            for y in stride(from: img.height - 1, through: 0, by: -1) {
                let rowOff = y * img.width * 4
                for x in 0..<img.width {
                    let s = rowOff + x * 4
                    let d = x * 4
                    rowBuf[d + 0] = base[s + 2] // B
                    rowBuf[d + 1] = base[s + 1] // G
                    rowBuf[d + 2] = base[s + 0] // R
                    rowBuf[d + 3] = base[s + 3] // A
                }
                out.append(contentsOf: rowBuf)
            }
        }
        return out
    }

    public static func decodeDib(_ data: Data) -> RgbaImage? {
        guard data.count >= 40 else { return nil }
        let headerSize = Int(data.readLE(UInt32.self, at: 0))
        guard headerSize >= 40, data.count >= headerSize else { return nil }
        let width = Int(data.readLE(Int32.self, at: 4))
        let rawHeight = Int(data.readLE(Int32.self, at: 8))
        let bpp = Int(data.readLE(UInt16.self, at: 14))
        let compression = data.readLE(UInt32.self, at: 16)
        let clrUsed = Int(data.readLE(UInt32.self, at: 32))
        guard width > 0, rawHeight != 0, width <= 16384, abs(rawHeight) <= 16384 else {
            return nil
        }
        guard (bpp == 32 || bpp == 24 || bpp == 16 || bpp == 8),
              (compression == 0 || compression == 3) else {
            return nil
        }
        if bpp == 8 && compression != 0 {
            return nil
        }
        let height = abs(rawHeight)
        let topDown = rawHeight < 0
        let srcStride = ((width * bpp + 31) / 32) * 4

        var rMask: UInt32 = 0x00FF_0000
        var gMask: UInt32 = 0x0000_FF00
        var bMask: UInt32 = 0x0000_00FF
        var aMask: UInt32 = 0xFF00_0000
        var hasExplicitNoAlpha = false
        var pixelOffset = headerSize

        if compression == 3 {
            // BI_BITFIELDS: 3 masks follow a 40-byte BITMAPINFOHEADER, or reside at offset 40 in V2/V3/V4/V5 headers.
            guard data.count >= 52 else { return nil }
            rMask = data.readLE(UInt32.self, at: 40)
            gMask = data.readLE(UInt32.self, at: 44)
            bMask = data.readLE(UInt32.self, at: 48)
            if headerSize == 40 {
                pixelOffset = 52
                aMask = 0
                hasExplicitNoAlpha = true
            } else if headerSize >= 56 && data.count >= 56 {
                aMask = data.readLE(UInt32.self, at: 52)
                hasExplicitNoAlpha = (aMask == 0)
            } else {
                aMask = 0
                hasExplicitNoAlpha = true
            }
        } else if bpp == 16 {
            // Default 16-bpp BI_RGB is XRGB1555.
            rMask = 0x7C00
            gMask = 0x03E0
            bMask = 0x001F
            aMask = 0
            hasExplicitNoAlpha = true
        } else if bpp == 32 && headerSize >= 108 && data.count >= 56 {
            // BITMAPV4/V5 BI_RGB with explicit bV4AlphaMask == 0 carries 0-filled XRGB pixels.
            let v4AlphaMask = data.readLE(UInt32.self, at: 52)
            if v4AlphaMask == 0 {
                hasExplicitNoAlpha = true
            }
        }

        let paletteOffset = pixelOffset
        var paletteCount = 0
        if bpp == 8 {
            paletteCount = (clrUsed > 0 && clrUsed <= 256) ? clrUsed : 256
            pixelOffset += paletteCount * 4
        } else if clrUsed > 0 && clrUsed <= 256 {
            pixelOffset += clrUsed * 4
        }

        guard pixelOffset >= 40,
              data.count >= pixelOffset + srcStride * height else { return nil }

        let rShift = maskChannelInfo(rMask)
        let gShift = maskChannelInfo(gMask)
        let bShift = maskChannelInfo(bMask)
        let aShift = maskChannelInfo(aMask)

        let byteCount = width * height * 4
        var rgba = Data(count: byteCount)
        var anyNonZeroAlpha = false

        data.withUnsafeBytes { srcRaw in
            rgba.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                for y in 0..<height {
                    let srcY = topDown ? y : (height - 1 - y)
                    let sRow = pixelOffset + srcY * srcStride
                    let dRow = y * width * 4

                    switch bpp {
                    case 32:
                        if compression == 0 {
                            for x in 0..<width {
                                let s = sRow + x * 4
                                let d = dRow + x * 4
                                dst[d + 0] = src[s + 2]
                                dst[d + 1] = src[s + 1]
                                dst[d + 2] = src[s + 0]
                                let a: UInt8 = hasExplicitNoAlpha ? 255 : src[s + 3]
                                dst[d + 3] = a
                                if a != 0 { anyNonZeroAlpha = true }
                            }
                        } else {
                            for x in 0..<width {
                                let s = sRow + x * 4
                                let d = dRow + x * 4
                                let px = UInt32(src[s])
                                    | (UInt32(src[s + 1]) << 8)
                                    | (UInt32(src[s + 2]) << 16)
                                    | (UInt32(src[s + 3]) << 24)
                                dst[d + 0] = extractChannel(px, info: rShift)
                                dst[d + 1] = extractChannel(px, info: gShift)
                                dst[d + 2] = extractChannel(px, info: bShift)
                                let a: UInt8 = hasExplicitNoAlpha ? 255 : extractChannel(px, info: aShift)
                                dst[d + 3] = a
                                if a != 0 { anyNonZeroAlpha = true }
                            }
                        }
                    case 24:
                        anyNonZeroAlpha = true
                        for x in 0..<width {
                            let s = sRow + x * 3
                            let d = dRow + x * 4
                            dst[d + 0] = src[s + 2]
                            dst[d + 1] = src[s + 1]
                            dst[d + 2] = src[s + 0]
                            dst[d + 3] = 255
                        }
                    case 16:
                        anyNonZeroAlpha = true
                        for x in 0..<width {
                            let s = sRow + x * 2
                            let d = dRow + x * 4
                            let px = UInt32(src[s]) | (UInt32(src[s + 1]) << 8)
                            dst[d + 0] = extractChannel(px, info: rShift)
                            dst[d + 1] = extractChannel(px, info: gShift)
                            dst[d + 2] = extractChannel(px, info: bShift)
                            dst[d + 3] = 255
                        }
                    case 8:
                        anyNonZeroAlpha = true
                        for x in 0..<width {
                            let idx = Int(src[sRow + x])
                            let d = dRow + x * 4
                            if idx < paletteCount {
                                let p = paletteOffset + idx * 4
                                dst[d + 0] = src[p + 2]
                                dst[d + 1] = src[p + 1]
                                dst[d + 2] = src[p + 0]
                                dst[d + 3] = 255
                            } else {
                                dst[d + 0] = 0
                                dst[d + 1] = 0
                                dst[d + 2] = 0
                                dst[d + 3] = 255
                            }
                        }
                    default:
                        break
                    }
                }

                // Win32 GDI 32-bpp BI_RGB bitmaps (`CreateCompatibleBitmap` / `BitBlt` / `PrintScreen`)
                // leave `rgbReserved == 0` across every pixel. Treat all-zero alpha as opaque 255.
                if bpp == 32 && !anyNonZeroAlpha {
                    for i in stride(from: 3, to: byteCount, by: 4) {
                        dst[i] = 255
                    }
                }
            }
        }
        return RgbaImage(width: width, height: height, rgba: rgba)
    }

    private struct ChannelMaskInfo {
        let mask: UInt32
        let shift: Int
        let maxVal: UInt32
    }

    private static func maskChannelInfo(_ mask: UInt32) -> ChannelMaskInfo {
        guard mask != 0 else { return ChannelMaskInfo(mask: 0, shift: 0, maxVal: 0) }
        let shift = mask.trailingZeroBitCount
        let maxVal = mask >> shift
        return ChannelMaskInfo(mask: mask, shift: shift, maxVal: maxVal)
    }

    @inline(__always)
    private static func extractChannel(_ pixel: UInt32, info: ChannelMaskInfo) -> UInt8 {
        guard info.maxVal != 0 else { return 0 }
        let raw = (pixel & info.mask) >> info.shift
        if info.maxVal == 255 {
            return UInt8(truncatingIfNeeded: raw)
        }
        if info.maxVal > 255 {
            let extraBits = 32 - info.maxVal.leadingZeroBitCount - 8
            return UInt8(truncatingIfNeeded: raw >> max(0, extraBits))
        }
        return UInt8(min(255, (raw * 255 + info.maxVal / 2) / info.maxVal))
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var val: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &val) { dst in
            copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: val)
    }
}
