#if canImport(AppKit)
import AppKit
#else
import UIKit
import QuickLook
#endif
import ImageIO
import UniformTypeIdentifiers
import FoolscapStore
import FoolscapUI

/// One sitting of the system's Markup editor over a note's picture: the Markup action
/// extension on the Mac (the one Notes and Mail offer on a picture, reached as a sharing
/// service), Quick Look's editor on the phone (its pen button). Nothing of ours draws: the
/// editor is handed a copy of the picture in a temporary folder, never the notebook's file,
/// and `finish` gets the bytes it left, or nil when it was cancelled or nothing came back.
/// `OverlayController.markUp` holds the sitting and files the result.
@MainActor
final class PictureMarkup: NSObject {
    private let original: Data
    /// The copy the editor works on, in a folder of its own.
    private let working: URL
    private weak var view: ResizableImageView?
    private var finish: ((Data?) -> Void)?

    init(name: String, data: Data, view: ResizableImageView, finish: @escaping (Data?) -> Void) {
        original = data
        working = FileManager.default.temporaryDirectory
            .appendingPathComponent("FoolscapMarkup-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
        self.view = view
        self.finish = finish
    }

    private func writeWorkingCopy() -> Bool {
        do {
            try FileManager.default.createDirectory(at: working.deletingLastPathComponent(), withIntermediateDirectories: true)
            try original.write(to: working)
            return true
        } catch { return false }
    }

    /// The sitting is over: report once and take the temporary folder away.
    private func end(_ data: Data?) {
        guard let finish else { return }
        self.finish = nil
        try? FileManager.default.removeItem(at: working.deletingLastPathComponent())
        finish(data)
    }

    // MARK: Filing the result

    /// The name a marked-up picture is filed under: `shot.png` gives `shot-markup.png`, and
    /// one marked up again `shot-markup-2.png`, never `shot-markup-markup.png`.
    nonisolated static func markedName(for name: String, ext: String, taken: (String) -> Bool) -> String {
        var base = (name as NSString).deletingPathExtension
        if let suffix = base.range(of: #"-markup(-\d+)?$"#, options: .regularExpression) { base.removeSubrange(suffix) }
        var candidate = "\(base)-markup.\(ext)", n = 2
        while taken(candidate) { candidate = "\(base)-markup-\(n).\(ext)"; n += 1 }
        return candidate
    }

    /// Write the marked-up picture beside `file` with the extension its header says (the
    /// editor may hand a PNG back for a JPEG). Returns the new file's name, nil when the
    /// bytes are no picture or the folder cannot be written.
    static func write(_ data: Data, beside file: URL) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return nil }
        let folder = file.deletingLastPathComponent()
        let ext = type.preferredFilenameExtension ?? file.pathExtension
        let name = markedName(for: file.lastPathComponent, ext: ext) {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        do { try FileIO.write(data, to: folder.appendingPathComponent(name)) } catch { return nil }
        return name
    }
}

#if canImport(AppKit)

extension PictureMarkup: NSSharingServiceDelegate {
    /// The Markup action extension (`MarkupUI.framework/PlugIns/Markup.appex`).
    private static let serviceName = NSSharingService.Name("com.apple.MarkupUI.Markup")
    /// Whether this system has the extension; the menu item and the badge go without it.
    static let isAvailable = NSSharingService(named: serviceName) != nil

    /// Put the editor up over the window. False when it cannot take the picture.
    func begin() -> Bool {
        guard let service = NSSharingService(named: Self.serviceName), writeWorkingCopy() else { return false }
        guard service.canPerform(withItems: [working]) else { end(nil); return false }
        service.delegate = self
        service.perform(withItems: [working])
        return true
    }

    /// Done. On macOS 27 the editor hands back one `NSItemProvider` offering `public.png`
    /// (found 2026-12-01); the other shapes are taken too, in case another release differs.
    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        for item in items {
            if let provider = item as? NSItemProvider { load(provider); return }
            if let url = item as? URL, let data = try? Data(contentsOf: url) { end(data); return }
            if let data = item as? Data { end(data); return }
            if let image = item as? NSImage, let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { end(png); return }
        }
        // Nothing handed back: the editor may have written over the copy it was given.
        end(try? Data(contentsOf: working))
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        end(nil)   // Cancel arrives here too
    }

    /// The edited picture out of an item provider: its bytes under the first image type it
    /// offers, else the file its URL names.
    private func load(_ provider: NSItemProvider) {
        let types = provider.registeredTypeIdentifiers
        if let image = types.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: image) { data, _ in
                Task { @MainActor in self.end(data ?? (try? Data(contentsOf: self.working))) }
            }
        } else if let file = types.first(where: { UTType($0)?.conforms(to: .url) == true }) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: file) { data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                let bytes = url.flatMap { try? Data(contentsOf: $0) }
                Task { @MainActor in self.end(bytes ?? (try? Data(contentsOf: self.working))) }
            }
        } else {
            end(try? Data(contentsOf: working))
        }
    }

    // The editor grows out of the picture on the page and settles back into it.

    func sharingService(_ sharingService: NSSharingService, sourceFrameOnScreenForShareItem item: Any) -> NSRect {
        guard let view, let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    func sharingService(_ sharingService: NSSharingService, transitionImageForShareItem item: Any,
                        contentRect: UnsafeMutablePointer<NSRect>) -> NSImage? {
        view?.imageView.image
    }

    func sharingService(_ sharingService: NSSharingService, sourceWindowForShareItems items: [Any],
                        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>) -> NSWindow? {
        view?.window
    }
}

#else

extension PictureMarkup: QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
    /// Present Quick Look over the page with the copy, editable in place: its pen button is
    /// Markup, and Done writes the drawing into the copy.
    func begin() -> Bool {
        guard writeWorkingCopy() else { return false }
        var presenter = view?.window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        guard let presenter else { end(nil); return false }
        let controller = QLPreviewController()
        controller.dataSource = self
        controller.delegate = self
        presenter.present(controller, animated: true)
        return true
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        working as NSURL
    }

    func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode {
        .updateContents
    }

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        end(try? Data(contentsOf: working))
    }
}

#endif
