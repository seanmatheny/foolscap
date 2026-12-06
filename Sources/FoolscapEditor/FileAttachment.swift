#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import QuickLookThumbnailing
import UniformTypeIdentifiers
import FoolscapUI

/// What the editor shows for a file attached to a note (a line `[Report.pdf](../Attachments/…)`):
/// a PDF's first page, Quick Look's thumbnail of anything else it can draw (Word, Excel, Keynote,
/// text…), or the file's icon, with the name, page count and size on a strip along the bottom.
/// The file is never changed; a double click (a double tap on the phone) opens it.
enum FileAttachment {
    /// What the strip says, read once per file.
    struct Info: Sendable {
        var pageCount: Int?
        var byteCount: Int64?
        /// A PDF's first page in points (turned as the page says), else nil.
        var pageSize: CGSize?
        var exists: Bool
    }

    nonisolated static func info(_ url: URL) -> Info {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey, .isDirectoryKey])
        let exists = FileManager.default.fileExists(atPath: url.path)
        var info = Info(pageCount: nil, byteCount: values?.fileSize.map(Int64.init), pageSize: nil, exists: exists)
        if values?.isDirectory == true { info.byteCount = values?.totalFileAllocatedSize.map(Int64.init) }
        if url.pathExtension.lowercased() == "pdf", let doc = CGPDFDocument(url as CFURL), !doc.isEncrypted || doc.isUnlocked {
            info.pageCount = doc.numberOfPages
            if let page = doc.page(at: 1) {
                let box = page.getBoxRect(.cropBox)
                let turned = abs(page.rotationAngle) % 180 == 90
                info.pageSize = turned ? CGSize(width: box.height, height: box.width) : box.size
            }
        }
        return info
    }

    /// "12 pages · 1.2 MB", "1 page · 80 KB", "40 KB", or "Not found" for a file that is gone.
    static func details(_ info: Info) -> String {
        guard info.exists else { return "Not found" }
        var parts: [String] = []
        if let pages = info.pageCount { parts.append(pages == 1 ? "1 page" : "\(pages) pages") }
        if let bytes = info.byteCount { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }

    /// The size the block is laid out at before (and, for a PDF, whatever) the thumbnail says:
    /// a PDF's first page as it is printed, an icon's box, else an A4 page that the thumbnail's
    /// shape corrects when it comes. Shown 320 pt tall at most until dragged larger, as a picture
    /// is; the natural size is how large a drag can make it.
    static func naturalSize(_ info: Info) -> CGSize {
        if let page = info.pageSize, page.width > 0, page.height > 0 { return page }
        return info.exists ? CGSize(width: 595, height: 842) : iconSize
    }

    /// An icon is shown at this size, not stretched to a page's: wide enough for a name.
    static let iconSize = CGSize(width: 240, height: 150)

    /// A thumbnail and whether it is the file's content (a page) or only its icon.
    struct Thumbnail: @unchecked Sendable {
        let image: CGImage
        let isIcon: Bool
    }

    /// Quick Look's drawing of the file at `size` points, off the main thread; nil when it has
    /// none (a missing file).
    nonisolated static func thumbnail(_ url: URL, size: CGSize, scale: CGFloat) async -> Thumbnail? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: [.icon, .thumbnail])
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                guard let rep else { continuation.resume(returning: nil); return }
                continuation.resume(returning: Thumbnail(image: rep.cgImage, isIcon: rep.type == .icon))
            }
        }
    }

    /// A PDF's first page drawn now, `maxPixels` on its longest side, on white: printing cannot
    /// wait for Quick Look. Nil for anything that is not a readable PDF.
    nonisolated static func firstPage(_ url: URL, maxPixels: CGFloat) -> CGImage? {
        guard url.pathExtension.lowercased() == "pdf", let doc = CGPDFDocument(url as CFURL), let page = doc.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let turned = abs(page.rotationAngle) % 180 == 90
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = maxPixels / max(size.width, size.height)
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: w, height: h), rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }

    /// The natural size for a thumbnail that came back: a page keeps its own shape, an A4 page's
    /// 842 pt on its longest side; an icon is the icon's box.
    static func naturalSize(for thumbnail: Thumbnail) -> CGSize {
        if thumbnail.isIcon { return iconSize }
        let w = CGFloat(thumbnail.image.width), h = CGFloat(thumbnail.image.height)
        guard w > 0, h > 0 else { return iconSize }
        let scale = 842 / max(w, h)
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }
}

#if canImport(UIKit) && !canImport(AppKit)
import QuickLook

/// Quick Look over the page showing one attached file, read only: the phone's way to open it.
@MainActor
final class FilePreview: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
    private let url: URL
    private let onEnd: () -> Void

    init(url: URL, onEnd: @escaping () -> Void) {
        self.url = url
        self.onEnd = onEnd
    }

    func present(from view: UIView) -> Bool {
        var presenter = view.window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        guard let presenter else { return false }
        let controller = QLPreviewController()
        controller.dataSource = self
        controller.delegate = self
        presenter.present(controller, animated: true)
        return true
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        url as NSURL
    }

    func previewControllerDidDismiss(_ controller: QLPreviewController) { onEnd() }
}
#endif
