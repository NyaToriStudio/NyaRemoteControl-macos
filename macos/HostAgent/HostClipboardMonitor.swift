import AppKit
import Foundation
import NyaMacCore

/// Monitors macOS `NSPasteboard.general` on the host for copied text, images (encoded as CF_DIB),
/// and files/folders, and applies incoming remote clipboard items — including lazy on-demand file
/// paste via `NSPasteboardItemDataProvider` so copied files only transfer when `⌘V` is pressed.
final class HostClipboardMonitor: NSObject, NSPasteboardItemDataProvider {
    var onLocalText: ((String) -> Void)?
    var onLocalImageDib: ((Data) -> Void)?
    var onLocalFiles: (([String]) -> Void)?
    /// Synchronous callback invoked when an app actually pastes promised remote files:
    /// requests `transferId` from `nya-host-daemon` and waits until files arrive on disk.
    var onFetchPromisedOffer: ((UInt64) -> Bool)?

    private var timer: DispatchSourceTimer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount

    // Active promised offer state for `NSPasteboardItemDataProvider`
    private let promiseLock = NSLock()
    private var activeOfferId: UInt64 = 0
    private var itemUrlByItem: [ObjectIdentifier: URL] = [:]
    private var activeOfferFetched = false

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + .milliseconds(350), repeating: .milliseconds(350))
        t.setEventHandler { [weak self] in
            self?.pollPasteboard()
        }
        t.resume()
        self.timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Apply Remote -> Local Pasteboard

    func applyRemoteText(_ text: String) {
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            self.lastChangeCount = pb.changeCount
        }
    }

    func applyRemoteDibImage(_ dib: Data) {
        guard let img = DibCodec.decodeDib(dib) else { return }
        DispatchQueue.main.async {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: img.width,
                pixelsHigh: img.height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: img.width * 4,
                bitsPerPixel: 32
            ), let dst = rep.bitmapData else { return }
            img.rgba.copyBytes(to: dst, count: img.rgba.count)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(png, forType: .png)
            self.lastChangeCount = pb.changeCount
        }
    }

    /// Put already-received local file paths directly onto `NSPasteboard` (e.g. after drag-and-drop `Save` or completed paste).
    func applyRemoteFiles(_ paths: [String]) {
        let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
        guard !urls.isEmpty else { return }
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(urls)
            self.lastChangeCount = pb.changeCount
        }
    }

    /// Register lazy on-demand promised file URLs for an incoming `FileOffer`:
    /// zero bytes are transferred until a macOS app requests `.fileURL` on `⌘V`!
    func registerPromisedFileOffer(transferId: UInt64, topLevelTargetPaths: [String]) {
        guard !topLevelTargetPaths.isEmpty else { return }
        DispatchQueue.main.async {
            self.promiseLock.lock()
            self.activeOfferId = transferId
            self.activeOfferFetched = false
            self.itemUrlByItem.removeAll()

            var items: [NSPasteboardItem] = []
            for p in topLevelTargetPaths {
                let item = NSPasteboardItem()
                let url = URL(fileURLWithPath: p)
                self.itemUrlByItem[ObjectIdentifier(item)] = url
                item.setDataProvider(self, forTypes: [.fileURL])
                items.append(item)
            }
            self.promiseLock.unlock()

            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(items)
            self.lastChangeCount = pb.changeCount
        }
    }

    // MARK: - NSPasteboardItemDataProvider (fires on ⌘V paste)

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .fileURL else { return }
        promiseLock.lock()
        let tid = activeOfferId
        let alreadyFetched = activeOfferFetched
        let url = itemUrlByItem[ObjectIdentifier(item)]
        promiseLock.unlock()

        guard tid != 0, let url else { return }
        if !alreadyFetched {
            let ok = onFetchPromisedOffer?(tid) ?? false
            promiseLock.lock()
            if activeOfferId == tid {
                activeOfferFetched = ok
            }
            promiseLock.unlock()
            if !ok { return }
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        item.setString(url.absoluteString, forType: .fileURL)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        promiseLock.lock()
        activeOfferId = 0
        activeOfferFetched = false
        itemUrlByItem.removeAll()
        promiseLock.unlock()
    }

    // MARK: - Poll Local -> Remote

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let paths = urls.map { $0.path }.filter { !$0.isEmpty }
            if !paths.isEmpty {
                onLocalFiles?(paths)
                return
            }
        }
        if let str = pb.string(forType: .string), !str.isEmpty {
            onLocalText?(str)
            return
        }
        if let img = NSImage(pasteboard: pb),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let rgba = Self.extractRgba(rep),
           let dib = DibCodec.encodeDib(from: rgba) {
            onLocalImageDib?(dib)
        }
    }

    private static func extractRgba(_ rep: NSBitmapImageRep) -> DibCodec.RgbaImage? {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w > 0, h > 0, let cg = rep.cgImage else { return nil }
        var data = Data(count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? DibCodec.RgbaImage(width: w, height: h, rgba: data) : nil
    }
}
