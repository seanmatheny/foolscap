#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import ImageIO
import LinkPresentation
import UniformTypeIdentifiers
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// Places real views (images, link cards) under the markdown lines that
/// reference them. The text storage is untouched: the styler reserves space
/// below the line with paragraph spacing, and this controller positions a
/// subview in that space after each layout pass. Shared by both platforms'
/// text views (the views it places, `ResizableImageView` and `LinkCardView`,
/// are each toolkit's own); both lay their text out y-down, so the arithmetic
/// is the same.
@MainActor
final class OverlayController {
    unowned let textView: MarkdownTextView
    private var overlays: [Key: Overlay] = [:]
    /// Decoded pictures by image path, shared by every editor (a day switch makes a
    /// new one) and bounded. Each is decoded at the size it is shown (the column's
    /// width or 320 pt tall, times the backing scale), not at 1800 px, and decoded
    /// again larger only when a picture is dragged wider or printed; the image views
    /// hold the ones in the open note anyway, so the cache only needs to cover a
    /// return to a note.
    private static let sharedImageCache: NSCache<NSString, DecodedImage> = {
        let cache = NSCache<NSString, DecodedImage>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()
    private var imageCache: NSCache<NSString, DecodedImage> { Self.sharedImageCache }
    /// A decoded picture, sized in points as the markdown lays it out, and the
    /// longest side in pixels it covers (the size asked for, when the file is smaller).
    private final class DecodedImage {
        let image: PlatformImage
        /// The natural size in points, as the header gives it.
        let size: CGSize
        let pixels: CGFloat
        init(image: PlatformImage, size: CGSize, pixels: CGFloat) { self.image = image; self.size = size; self.pixels = pixels }
    }
    /// The longest side, in pixels, each picture is wanted at; a decode in flight
    /// that was asked for less is followed by another.
    private var wantedPixels: [String: CGFloat] = [:]
    /// Display sizes read from image headers, so space is reserved before decoding.
    private var imageSizes: [String: CGSize] = [:]
    private var decoding: Set<String> = []
    /// Images that could not be read, and when: not retried on every styling pass.
    private var failures: [String: Date] = [:]
    private static let failureRetryInterval: TimeInterval = 10

    nonisolated static let maxImageHeight: CGFloat = 320
    nonisolated static let linkCardHeight: CGFloat = 96
    nonisolated static let linkCardMaxWidth: CGFloat = 520

    /// An overlay's identity: its image path or URL, and which occurrence of it
    /// in the note (the same picture can appear twice). Line numbers are not part
    /// of it, so typing above an overlay moves it instead of rebuilding it.
    struct Key: Hashable {
        var target: String      // "img:" + path or "url:" + URL
        var occurrence: Int
    }

    final class Overlay {
        let key: Key
        let view: PlatformView
        var lineIndex: Int
        /// Natural size; images scale to the available width, cards keep a fixed height.
        var naturalSize: CGSize
        let isImage: Bool
        /// Width the user chose by dragging, stored in the markdown as `|width`.
        var requestedWidth: CGFloat?
        init(key: Key, view: PlatformView, lineIndex: Int, naturalSize: CGSize, isImage: Bool, requestedWidth: CGFloat? = nil) {
            self.key = key; self.view = view; self.lineIndex = lineIndex; self.naturalSize = naturalSize
            self.isImage = isImage; self.requestedWidth = requestedWidth
        }

        func displaySize(availableWidth: CGFloat) -> CGSize {
            if isImage {
                let maxWidth = min(availableWidth, requestedWidth ?? .greatestFiniteMagnitude)
                let cap = requestedWidth == nil ? OverlayController.maxImageHeight : .greatestFiniteMagnitude
                let scale = min(1, min(maxWidth / naturalSize.width, cap / naturalSize.height))
                return CGSize(width: (naturalSize.width * scale).rounded(), height: (naturalSize.height * scale).rounded())
            }
            return CGSize(width: min(availableWidth, naturalSize.width), height: naturalSize.height)
        }
    }

    init(textView: MarkdownTextView) { self.textView = textView }

    /// Recompute the overlay set from the block map; returns true when
    /// paragraph spacing needs to change (caller restyles).
    @discardableResult
    func sync(map: BlockMap) -> Bool {
        var wanted: [(key: Key, line: ScannedLine, width: CGFloat?)] = []
        var occurrences: [String: Int] = [:]
        func key(_ target: String) -> Key {
            let n = occurrences[target, default: 0]
            occurrences[target] = n + 1
            return Key(target: target, occurrence: n)
        }
        // Pictures and cards inside a folded section go with it.
        for line in map.lines where !textView.styler.isHidden(line: line.index) {
            switch line.kind {
            case .imageLine(let alt, let path):
                wanted.append((key("img:" + path), line, BlockMap.imageAlt(alt).width.map { CGFloat($0) }))
            case .urlLine(let url): wanted.append((key("url:" + url), line, nil))
            case .fileLine(let name, let path):
                wanted.append((key("file:" + path), line, BlockMap.imageAlt(name).width.map { CGFloat($0) }))
            default: break
            }
        }
        var seen = Set<Key>()
        var heights: [Int: CGFloat] = [:]
        var changed = false
        for (key, line, width) in wanted {
            seen.insert(key)
            let overlay: Overlay
            if let existing = overlays[key] {
                overlay = existing
                if overlay.lineIndex != line.index { overlay.lineIndex = line.index; changed = true }
                if overlay.isImage, overlay.requestedWidth != width { overlay.requestedWidth = width; changed = true }
            } else {
                guard let made = makeOverlay(key: key, line: line) else { continue }
                overlay = made
                overlays[key] = overlay
                textView.addSubview(overlay.view)
                changed = true
            }
            heights[line.index] = reserved(for: overlay.displaySize(availableWidth: availableWidth()).height)
        }
        for (key, overlay) in overlays where !seen.contains(key) {
            if overlay === selectedOverlay { select(line: nil) }
            #if canImport(AppKit)
            // The note changed under a picture being dragged: the drag is off.
            if key == moveKey { endMove(drop: false) }
            #endif
            overlay.view.removeFromSuperview()
            overlays[key] = nil
            changed = true
        }
        if syncTables(map: map, heights: &heights) { changed = true }
        // The header's space follows the opening heading, as a picture's follows its line.
        if let anchor = textView.headerAnchor, textView.headerReservation > 0 {
            heights[anchor] = (heights[anchor] ?? textView.palette.pitch) + textView.headerReservation
        }
        if heights != textView.styler.overlayHeights {
            textView.styler.overlayHeights = heights
            changed = true
        }
        return changed
    }

    /// Total height of an overlay paragraph (its collapsed line plus the picture),
    /// rounded up to whole ruled lines so the text after it stays on the ruling.
    private func reserved(for height: CGFloat) -> CGFloat {
        let pitch = textView.palette.pitch
        return (ceil((height + 10) / pitch)) * pitch
    }

    private func makeOverlay(key: Key, line: ScannedLine) -> Overlay? {
        switch line.kind {
        case .imageLine(let alt, let path):
            let decoded = imageCache.object(forKey: path as NSString)
            guard let size = decoded?.size ?? imageSize(path) else { return nil }
            let iv = ResizableImageView(image: decoded?.image, size: size, path: path)
            iv.decodedPixels = decoded?.pixels ?? 0
            iv.selectionColor = textView.palette.accent
            iv.onResize = { [weak self] width in self?.commitWidth(width, key: key) }
            iv.onReveal = { [weak self] in self?.revealLine(forKey: key) }
            iv.onCopy = { [weak self] in self?.copyImage(path: path) ?? false }
            iv.onMarkUp = { [weak self] in self?.markUp(key: key) }
            #if canImport(AppKit)
            iv.onShowInFinder = { [weak self] in self?.showInFinder(path: path) }
            iv.onMoveBegan = { [weak self] in self?.beginMove(key: key) ?? false }
            iv.onMoveDragged = { [weak self] in self?.trackMove() }
            iv.onMoveEnded = { [weak self] in self?.endMove(drop: true) }
            #endif
            iv.onSelect = { [weak self] in
                // The Mac's click takes the focus for ⌘C; a phone's tap must not raise the keyboard.
                #if canImport(AppKit)
                self?.focusTextView()
                #endif
                self?.placeCaret(onKey: key)
            }
            let overlay = Overlay(key: key, view: iv, lineIndex: line.index, naturalSize: size, isImage: true,
                                  requestedWidth: BlockMap.imageAlt(alt).width.map { CGFloat($0) })
            decodeIfNeeded(overlay)
            return overlay
        case .fileLine(let rawName, let path):
            guard textView.features.contains(.attachments) else { return nil }
            return makeFileOverlay(key: key, line: line, rawName: rawName, path: path)
        case .urlLine(let urlString):
            guard textView.features.contains(.linkPreviews), let url = URL(string: urlString) else { return nil }
            let card = LinkCardView(url: url)
            card.selectionColor = textView.palette.accent
            card.onReveal = { [weak self] in self?.revealLine(forKey: key) }
            card.onShowAsText = { [weak self] in
                guard let self, let overlay = self.overlays[key] else { return }
                self.textView.showLinkAsText(line: overlay.lineIndex)
            }
            if let metadata = LinkPreviewCache.shared.cached(url) {
                card.linkView.metadata = metadata
            } else {
                // A URL being typed makes a new card per keystroke: only fetch
                // for one that is still in place after a short pause.
                Task { @MainActor [weak card] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let card, card.superview != nil else { return }
                    LinkPreviewCache.shared.metadata(for: url) { [weak card] metadata in
                        guard let card, let metadata else { return }
                        card.linkView.metadata = metadata
                    }
                }
            }
            return Overlay(key: key, view: card, lineIndex: line.index,
                           naturalSize: CGSize(width: Self.linkCardMaxWidth, height: Self.linkCardHeight), isImage: false)
        default:
            return nil
        }
    }

    /// The text column's left edge and width, inside the view's insets (an `NSSize`
    /// on the Mac, where both sides are the same; `UIEdgeInsets` on the phone).
    private var textLeft: CGFloat {
        #if canImport(AppKit)
        textView.textContainerInset.width
        #else
        textView.textContainerInset.left
        #endif
    }

    private func availableWidth() -> CGFloat {
        #if canImport(AppKit)
        let insets = textView.textContainerInset.width * 2
        #else
        let insets = textView.textContainerInset.left + textView.textContainerInset.right
        #endif
        return max(120, textView.bounds.width - insets)
    }

    private func focusTextView() {
        #if canImport(AppKit)
        textView.window?.makeFirstResponder(textView)
        #else
        textView.becomeFirstResponder()
        #endif
    }

    // MARK: Selecting and copying images

    /// The picture or card the caret rests on (at the end of its collapsed line), outlined in
    /// the accent colour; the text view keeps it in step with every selection change. ⌘C
    /// copies a selected picture.
    private(set) var selectedOverlay: Overlay?

    func select(line: Int?) {
        let overlay = line.flatMap { l in overlays.values.first { $0.lineIndex == l } }
        guard overlay !== selectedOverlay else { return }
        (selectedOverlay?.view as? SelectableOverlayView)?.isSelected = false
        selectedOverlay = overlay
        (overlay?.view as? SelectableOverlayView)?.isSelected = true
    }

    /// The selected picture; an attached file is not one (`selectedFile`).
    var selectedImage: ResizableImageView? { selectedOverlay.flatMap(picture) }
    var selectedFile: FileAttachmentView? { selectedOverlay?.view as? FileAttachmentView }

    /// The overlay's picture view, or nil for a card or an attached file (whose view is a
    /// picture view's subclass, but whose file is never decoded as an image).
    private func picture(_ overlay: Overlay) -> ResizableImageView? {
        guard let iv = overlay.view as? ResizableImageView, !(iv is FileAttachmentView) else { return nil }
        return iv
    }

    /// A click or tap on a picture puts the caret at the end of its line, which selects it.
    private func placeCaret(onKey key: Key) {
        guard let overlay = overlays[key], overlay.lineIndex < textView.styler.blockMap.lines.count else { return }
        let line = textView.styler.blockMap.lines[overlay.lineIndex]
        textView.markdownSelection = NSRange(location: line.range.location + line.range.length, length: 0)
    }

    /// Put the picture on the clipboard: the file's own bytes under its type (PNG,
    /// JPEG…), a TIFF for apps that only take that, and the file's URL so Finder
    /// and Mail can paste it as a file. Returns false when the file cannot be read.
    @discardableResult
    func copyImage(path: String) -> Bool {
        let url = fileURL(path)
        guard let data = try? Data(contentsOf: url) else { return false }
        #if canImport(UIKit)
        // The phone's pasteboard takes the file's bytes under their own type.
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
        } else if let image = UIImage(data: data) {
            UIPasteboard.general.image = image
        } else { return false }
        return true
        #else
        let item = NSPasteboardItem()
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        }
        if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        item.setString(url.absoluteString, forType: .fileURL)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item])
        return true
        #endif
    }

    /// Copy the selected picture, if there is one. False when nothing was selected.
    func copySelectedImage() -> Bool {
        if let file = selectedFile { return copyFile(path: file.path) }
        guard let selected = selectedImage else { return false }
        return copyImage(path: selected.path)
    }

    #if canImport(AppKit)
    func showInFinder(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL(path)])
    }
    #endif

    // MARK: Marking up a picture

    /// The system's Markup editor while it is up over a picture (one at a time).
    private var markup: PictureMarkup?

    /// Open the picture in the system's Markup editor (the Mac's Markup extension, Quick
    /// Look's on the phone). The editor works on a copy outside the notebook; when it hands
    /// back a changed picture, that is written beside the original and the line is pointed
    /// at it (`replacePicture`), so ⌘Z brings the unmarked picture back.
    func markUp(key: Key) {
        guard markup == nil, textView.isEditable, let overlay = overlays[key],
              let iv = picture(overlay),
              let original = try? Data(contentsOf: fileURL(iv.path)) else { Platform.beep(); return }
        let session = PictureMarkup(name: fileURL(iv.path).lastPathComponent, data: original, view: iv) { [weak self] edited in
            guard let self else { return }
            self.markup = nil
            #if canImport(AppKit)
            self.focusTextView()
            #endif
            if let edited, edited != original { self.replacePicture(key: key, with: edited) }
        }
        guard session.begin() else { Platform.beep(); return }
        markup = session
    }

    /// Mark up the picture the caret rests on. False when none is selected.
    func markUpSelectedImage() -> Bool {
        guard let selected = selectedOverlay, picture(selected) != nil else { return false }
        markUp(key: selected.key)
        return true
    }

    /// Write `data` as a new file beside the picture and rewrite its line to show that
    /// one, keeping the caption and the chosen width: one undoable edit, the original
    /// file left where it was. The caret ends on the line, so the picture stays selected.
    func replacePicture(key: Key, with data: Data) {
        guard let overlay = overlays[key], overlay.lineIndex < textView.styler.blockMap.lines.count else { return }
        let line = textView.styler.blockMap.lines[overlay.lineIndex]
        guard case .imageLine(let rawAlt, let path) = line.kind,
              let name = PictureMarkup.write(data, beside: fileURL(path)) else { Platform.beep(); return }
        // The path's own folder, as written (`../Attachments/<day>/`), with the new name.
        let folder = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        let (alt, width) = BlockMap.imageAlt(rawAlt)
        let replacement = BlockMap.imageLine(alt: alt, width: width, path: folder + name)
        guard textView.replace(line.range, with: replacement) else { return }
        textView.markdownSelection = NSRange(location: line.range.location + (replacement as NSString).length, length: 0)
    }

    // MARK: Images

    private func fileURL(_ path: String) -> URL {
        let base = textView.document.url.deletingLastPathComponent()
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path).standardizedFileURL
    }

    /// The picture's display size from its header (no decoding), or nil if it
    /// cannot be read; failures are remembered for a while.
    private func imageSize(_ path: String) -> CGSize? {
        if let size = imageSizes[path] { return size }
        if let failed = failures[path], Date().timeIntervalSince(failed) < Self.failureRetryInterval { return nil }
        let url = fileURL(path)
        if ICloudPlaceholders.isPlaceholder(url) { ICloudPlaceholders.startDownload(url) }
        guard let size = Self.headerSize(url) else { failures[path] = Date(); return nil }
        failures[path] = nil
        imageSizes[path] = size
        return size
    }

    /// The longest side, in pixels, the overlay shows its picture at.
    private func pixelsShown(_ overlay: Overlay) -> CGFloat {
        let size = overlay.displaySize(availableWidth: availableWidth())
        #if canImport(AppKit)
        let scale = textView.window?.backingScaleFactor ?? Platform.backingScale
        #else
        let scale = textView.window?.screen.scale ?? Platform.backingScale
        #endif
        return min(Self.maxThumbnailPixels, (max(size.width, size.height) * scale).rounded(.up))
    }

    /// Decode the picture at the size the overlay shows it, unless the bitmap it has
    /// already covers that (so a window made wider, or a picture dragged wider, gets
    /// a sharper decode; a return to the same size costs nothing).
    private func decodeIfNeeded(_ overlay: Overlay) {
        // Before the first layout the column has no width: wait for `reposition()`.
        guard let iv = picture(overlay), textView.bounds.width > 0 else { return }
        let wanted = pixelsShown(overlay)
        guard iv.decodedPixels < wanted else { return }
        // Coming back into view: the shared cache may still hold it.
        if let cached = imageCache.object(forKey: iv.path as NSString), cached.pixels >= wanted {
            iv.imageView.image = cached.image
            iv.decodedPixels = cached.pixels
            return
        }
        decode(iv.path, pixels: max(wanted, wantedPixels[iv.path] ?? 0))
    }

    /// Decode the picture off the main thread, then fill in every overlay showing it.
    private func decode(_ path: String, pixels: CGFloat) {
        wantedPixels[path] = pixels
        guard decoding.insert(path).inserted else { return }
        let url = fileURL(path)
        Task.detached(priority: .userInitiated) { [weak self] in
            let thumbnail = Self.thumbnail(url, maxPixels: pixels)
            await self?.decoded(path, thumbnail, refresh: true)
        }
    }

    /// Printing draws straight away and at the printer's resolution: every picture
    /// not yet decoded at full size is, synchronously.
    func finishDecodingNow() {
        holdsEveryPicture = true
        // An attached PDF's first page, drawn now: Quick Look's drawing comes too late to print.
        for overlay in overlays.values {
            guard let view = overlay.view as? FileAttachmentView,
                  let page = FileAttachment.firstPage(attachedFileURL(view.path), maxPixels: Self.maxThumbnailPixels) else { continue }
            view.showsIcon = false
            #if canImport(AppKit)
            view.imageView.image = NSImage(cgImage: page, size: overlay.naturalSize)
            #else
            view.imageView.image = UIImage(cgImage: page)
            #endif
            fileDrawnAt[overlay.key] = .greatestFiniteMagnitude
        }
        for overlay in overlays.values {
            guard let iv = picture(overlay), iv.decodedPixels < Self.maxThumbnailPixels else { continue }
            wantedPixels[iv.path] = Self.maxThumbnailPixels
            decoded(iv.path, Self.thumbnail(fileURL(iv.path), maxPixels: Self.maxThumbnailPixels), refresh: false, cache: false)
        }
    }

    /// `cache: false` for printing's full-size decodes: they are for the page being
    /// printed, and in the shared cache they replaced the display-size bitmaps, so the
    /// next editor on those notes held pictures at 1800 px after a PDF export.
    private func decoded(_ path: String, _ thumbnail: Thumbnail?, refresh: Bool, cache: Bool = true) {
        decoding.remove(path)
        let waiting = overlays.values.filter { picture($0)?.path == path }
        guard let thumbnail else {
            // Unreadable after all: drop the reserved space until the retry interval passes.
            failures[path] = Date()
            imageSizes[path] = nil
            wantedPixels[path] = nil
            for overlay in waiting { overlay.view.removeFromSuperview(); overlays[overlay.key] = nil }
            if refresh, !waiting.isEmpty { textView.refreshOverlays() }
            return
        }
        // Sized in points as the header said: the bitmap behind may be smaller than that.
        #if canImport(AppKit)
        let image = NSImage(cgImage: thumbnail.image, size: thumbnail.size)
        #else
        let image = UIImage(cgImage: thumbnail.image)
        #endif
        // A file smaller than asked for is as sharp as it gets: count the request as covered.
        let pixels = max(CGFloat(max(thumbnail.image.width, thumbnail.image.height)), thumbnail.requested)
        if cache, (imageCache.object(forKey: path as NSString)?.pixels ?? 0) <= pixels {
            imageCache.setObject(DecodedImage(image: image, size: thumbnail.size, pixels: pixels), forKey: path as NSString,
                                 cost: thumbnail.image.width * thumbnail.image.height * 4)
        }
        imageSizes[path] = thumbnail.size
        var resized = false
        let near = nearRect()
        for overlay in waiting {
            guard let iv = picture(overlay), iv.decodedPixels <= pixels else { continue }
            if overlay.naturalSize != thumbnail.size { overlay.naturalSize = thumbnail.size; resized = true }
            // Scrolled far away while it was decoding: the cache has it for the way back.
            if let near, !overlay.view.frame.intersects(near) { continue }
            iv.imageView.image = image
            iv.decodedPixels = pixels
        }
        if refresh, resized { textView.refreshOverlays() }
        // A larger size was asked for while this one was being decoded.
        if let wanted = wantedPixels[path], wanted > pixels { decode(path, pixels: wanted) }
    }

    /// A decoded picture, handed from the decoding task to the main actor once.
    private struct Thumbnail: @unchecked Sendable {
        let image: CGImage
        /// Natural size in points, from the header, whatever size the bitmap came out at.
        let size: CGSize
        /// The longest side asked for, in pixels.
        let requested: CGFloat
    }

    /// The picture decoded with `maxPixels` on its longest side.
    private nonisolated static func thumbnail(_ url: URL, maxPixels: CGFloat) -> Thumbnail? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let natural = naturalSize(props) else { return nil }
        let requested = min(maxPixels, maxThumbnailPixels)
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: requested,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
        return Thumbnail(image: cg, size: natural, requested: requested)
    }

    /// The most a picture is ever decoded at: printing, or one dragged out wide.
    private nonisolated static let maxThumbnailPixels: CGFloat = 1800

    /// The picture's natural size in points, from the header alone (no decoding).
    private nonisolated static func headerSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return naturalSize(props)
    }

    /// Points: a picture is laid out as if decoded at `maxThumbnailPixels`, and one
    /// wider than 1400 px is treated as 2x so screenshots do not look enormous.
    private nonisolated static func naturalSize(_ props: [CFString: Any]) -> CGSize? {
        guard let pixelWidth = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = props[kCGImagePropertyPixelHeight] as? CGFloat,
              pixelWidth > 0, pixelHeight > 0 else { return nil }
        var w = pixelWidth, h = pixelHeight
        // EXIF orientations 5-8 are quarter turns: the picture comes out transposed.
        if let orientation = props[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&w, &h) }
        let longest = max(w, h)
        if longest > maxThumbnailPixels {
            w = (w * maxThumbnailPixels / longest).rounded()
            h = (h * maxThumbnailPixels / longest).rounded()
        }
        let scale: CGFloat = pixelWidth > 1400 ? 2 : 1
        return CGSize(width: w / scale, height: h / scale)
    }

    /// The overlay whose view lies under `point` (text-view coordinates), if any.
    func overlayView(at point: CGPoint) -> PlatformView? {
        overlays.values.first { !$0.view.isHidden && $0.view.frame.contains(point) }?.view
    }

    /// Position every overlay under its line. Called from the text view's layout().
    /// Returns true if reserved heights are stale (the width changed) and a restyle is needed.
    @discardableResult
    func reposition() -> Bool {
        let map = textView.styler.blockMap
        let width = availableWidth()
        var stale = false
        for overlay in overlays.values {
            guard overlay.lineIndex < map.lines.count,
                  let bottom = textView.lineBottom(for: map.lines[overlay.lineIndex].range) else {
                overlay.view.isHidden = true; continue
            }
            overlay.view.isHidden = false
            let size = overlay.displaySize(availableWidth: width)
            if textView.styler.overlayHeights[overlay.lineIndex] != reserved(for: size.height) { stale = true }
            // Directly under the text line, inside the paragraph spacing reserved for it.
            overlay.view.frame = CGRect(x: textLeft, y: bottom + 4, width: size.width, height: size.height)
            if overlay.view is FileAttachmentView { drawFileIfNeeded(overlay) }
        }
        cullDistantPictures()
        if repositionTables(width: width) { stale = true }
        return stale
    }

    // MARK: Attached files

    /// Details read per file path (page count, size, a PDF's page size): read once, on the
    /// main thread, as a PDF's first page needs only its header and cross-reference table.
    private var fileInfos: [String: FileAttachment.Info] = [:]
    /// The longest side, in points, each file view's drawing was asked for (0 while one is
    /// coming), so a block dragged larger is drawn again sharper.
    private var fileDrawnAt: [Key: CGFloat] = [:]
    #if canImport(UIKit) && !canImport(AppKit)
    /// Quick Look while it shows an attached file (the phone's way to open one).
    private var filePreview: FilePreview?
    #endif

    /// The file a file line's path names: relative to the note, its `%20`s read as spaces when
    /// the path as written names nothing.
    private func attachedFileURL(_ path: String) -> URL {
        let url = fileURL(path)
        if !FileManager.default.fileExists(atPath: url.path), let decoded = path.removingPercentEncoding, decoded != path {
            return fileURL(decoded)
        }
        return url
    }

    private func makeFileOverlay(key: Key, line: ScannedLine, rawName: String, path: String) -> Overlay {
        let url = attachedFileURL(path)
        if ICloudPlaceholders.isPlaceholder(url) { ICloudPlaceholders.startDownload(url) }
        let info = fileInfos[path] ?? FileAttachment.info(url)
        // A file not there yet (iCloud still bringing it down) is looked for again next time.
        fileInfos[path] = info.exists ? info : nil
        let (name, width) = BlockMap.imageAlt(rawName)
        let size = FileAttachment.naturalSize(info)
        let view = FileAttachmentView(name: name, size: size, path: path)
        view.setDetails(FileAttachment.details(info))
        view.selectionColor = textView.palette.accent
        view.onResize = { [weak self] width in self?.commitWidth(width, key: key) }
        view.onReveal = { [weak self] in self?.revealLine(forKey: key) }
        view.onCopy = { [weak self] in self?.copyFile(path: path) ?? false }
        view.onOpen = { [weak self, weak view] in if let view { self?.openFile(path: path, from: view) } }
        #if canImport(AppKit)
        view.onShowInFinder = { [weak self] in self?.showInFinder(path: path) }
        view.onMoveBegan = { [weak self] in self?.beginMove(key: key) ?? false }
        view.onMoveDragged = { [weak self] in self?.trackMove() }
        view.onMoveEnded = { [weak self] in self?.endMove(drop: true) }
        #endif
        view.onSelect = { [weak self] in
            #if canImport(AppKit)
            self?.focusTextView()
            #endif
            self?.placeCaret(onKey: key)
        }
        if !info.exists { showMissing(view) }
        fileDrawnAt[key] = nil
        return Overlay(key: key, view: view, lineIndex: line.index, naturalSize: size, isImage: true,
                       requestedWidth: width.map { CGFloat($0) })
    }

    /// A file that is not there (moved, or not yet downloaded): a symbol in its place.
    private func showMissing(_ view: FileAttachmentView) {
        view.showsIcon = true
        #if canImport(AppKit)
        let config = NSImage.SymbolConfiguration(pointSize: 40, weight: .light)
        view.imageView.image = NSImage(systemSymbolName: "doc.questionmark", accessibilityDescription: "File not found")?
            .withSymbolConfiguration(config)
        view.imageView.contentTintColor = textView.palette.dimInk
        #else
        view.imageView.image = UIImage(systemName: "doc.questionmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .light))
        view.imageView.tintColor = textView.palette.dimInk
        #endif
    }

    /// Ask Quick Look for the file's first page (or icon) at the size the block is shown, unless
    /// it already drew it that large. On the main actor when it comes back; a drawing whose size
    /// differs from what was laid out (a document that is not page-shaped) resizes the block.
    private func drawFileIfNeeded(_ overlay: Overlay) {
        guard let view = overlay.view as? FileAttachmentView, !view.isHidden, textView.bounds.width > 0,
              FileManager.default.fileExists(atPath: attachedFileURL(view.path).path) else { return }
        let size = overlay.displaySize(availableWidth: availableWidth())
        let longest = max(size.width, size.height)
        if let drawn = fileDrawnAt[overlay.key], drawn == 0 || drawn >= longest { return }
        fileDrawnAt[overlay.key] = 0
        let key = overlay.key
        let url = attachedFileURL(view.path)
        #if canImport(AppKit)
        let scale = textView.window?.backingScaleFactor ?? Platform.backingScale
        #else
        let scale = textView.window?.screen.scale ?? Platform.backingScale
        #endif
        Task { @MainActor [weak self] in
            let thumbnail = await FileAttachment.thumbnail(url, size: size, scale: scale)
            guard let self, let overlay = self.overlays[key], let view = overlay.view as? FileAttachmentView else { return }
            guard let thumbnail else { self.fileDrawnAt[key] = longest; self.showMissing(view); return }
            self.fileDrawnAt[key] = thumbnail.isIcon ? .greatestFiniteMagnitude : longest
            view.showsIcon = thumbnail.isIcon
            #if canImport(AppKit)
            view.imageView.contentTintColor = nil
            view.imageView.image = NSImage(cgImage: thumbnail.image, size: NSSize(width: CGFloat(thumbnail.image.width) / scale,
                                                                                  height: CGFloat(thumbnail.image.height) / scale))
            #else
            view.imageView.image = UIImage(cgImage: thumbnail.image, scale: scale, orientation: .up)
            #endif
            // A PDF keeps its page's size; anything else takes the drawing's shape.
            guard self.fileInfos[view.path]?.pageSize == nil else { return }
            let natural = FileAttachment.naturalSize(for: thumbnail)
            if overlay.naturalSize != natural {
                overlay.naturalSize = natural
                self.textView.refreshOverlays()
            }
        }
    }

    /// Open the file in its own app (the Mac) or in Quick Look (the phone, whose share button
    /// offers the apps that take it).
    func openFile(path: String, from view: PlatformView) {
        let url = attachedFileURL(path)
        guard FileManager.default.fileExists(atPath: url.path) else { Platform.beep(); return }
        #if canImport(AppKit)
        NSWorkspace.shared.open(url)
        #else
        guard filePreview == nil else { return }
        let preview = FilePreview(url: url) { [weak self] in self?.filePreview = nil }
        if preview.present(from: view) { filePreview = preview }
        #endif
    }

    /// Open the attached file the caret rests on. False when none is selected.
    func openSelectedFile() -> Bool {
        guard let file = selectedFile else { return false }
        openFile(path: file.path, from: file)
        return true
    }

    /// Put the file on the clipboard as a file (Finder and Mail paste it as one).
    @discardableResult
    func copyFile(path: String) -> Bool {
        let url = attachedFileURL(path)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([url as NSURL])
        #else
        guard let data = try? Data(contentsOf: url) else { return false }
        let type = UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.data.identifier
        UIPasteboard.general.setData(data, forPasteboardType: type)
        return true
        #endif
    }

    // MARK: Pictures out of view

    /// Set while printing: every picture keeps its full-size bitmap until the job ends.
    var holdsEveryPicture = false

    /// The part of the note whose pictures keep their bitmaps: the visible part and two
    /// screens either way. Nil means all of it (no window yet, or printing).
    private func nearRect() -> CGRect? {
        guard !holdsEveryPicture, textView.window != nil else { return nil }
        #if canImport(AppKit)
        let visible = textView.visibleRect
        #else
        let visible = textView.bounds   // a scroll view's bounds are the part on screen
        #endif
        guard visible.height > 0 else { return nil }
        return visible.insetBy(dx: -visible.width, dy: -2 * visible.height)
    }

    /// Pictures near the visible part are decoded (or taken from the shared cache);
    /// those further away let go of their bitmaps, which only the views held: a day of
    /// forty screenshots kept every one in memory however far up the note it was. The
    /// layout keeps the header's size, so nothing moves. Runs on every reposition and,
    /// on the Mac, as the note scrolls.
    func cullDistantPictures() {
        let near = nearRect()
        for overlay in overlays.values where overlay.isImage {
            guard let iv = picture(overlay) else { continue }
            if near == nil || overlay.view.isHidden || overlay.view.frame.intersects(near!) {
                if !overlay.view.isHidden { decodeIfNeeded(overlay) }
            } else if iv.imageView.image != nil {
                iv.imageView.image = nil
                iv.decodedPixels = 0
            }
        }
    }

    // MARK: Tables

    /// The grids drawn over the note's tables, in the note's order. A table's source lines are
    /// styled away (`MarkdownStyler.gridTable`): each row's line is a hairline whose paragraph
    /// spacing is that row's height, so the grid's rows lie where their lines are and the text
    /// after the table keeps to the ruling.
    private(set) var grids: [TableGridView] = []
    /// What a table whose last row is the note's very last line needs under the text: the
    /// note's last paragraph gets no spacing for the row to stand in.
    private(set) var trailingTableRoom: CGFloat = 0
    private var selectionWasInTable = false

    /// Lay every table out again (cells that did not change keep their layout) and reserve
    /// each row's height on its line. True when a grid came or went.
    private func syncTables(map: BlockMap, heights: inout [Int: CGFloat]) -> Bool {
        trailingTableRoom = 0
        guard !map.tables.isEmpty || !grids.isEmpty else { return false }
        var changed = false
        var kept: [TableGridView] = []
        let width = availableWidth()
        let selection = textView.markdownSelection
        for span in map.tables where textView.styler.gridTable(atLine: span.first) != nil {
            let source = TableSource(span, in: map)
            guard !source.rows.isEmpty else { continue }
            let old = kept.count < grids.count ? grids[kept.count] : nil
            let layout = TableLayout(source: source, width: width, styler: textView.styler, selection: selection, reusing: old?.layout)
            if let old {
                old.layout = layout
                kept.append(old)
            } else {
                let grid = TableGridView(textView: textView, layout: layout)
                textView.addTableGrid(grid)
                kept.append(grid)
                changed = true
            }
            for (r, row) in source.rows.enumerated() { heights[row.line] = layout.rowHeight(r) }
            if span.last == map.lines.count - 1 { trailingTableRoom = max(0, layout.rowHeight(layout.rowCount - 1) - 1) }
        }
        for gone in grids.dropFirst(kept.count) {
            gone.removeFromSuperview()
            changed = true
        }
        grids = kept
        return changed
    }

    /// Put each grid over its lines: its top rule a rule's depth above the header's line, where
    /// the page's own ruling runs, so the grid's rules and the page's are the same lines. True
    /// when a table was laid out for another width.
    private func repositionTables(width: CGFloat) -> Bool {
        guard !grids.isEmpty else { return false }
        let map = textView.styler.blockMap
        let palette = textView.palette
        let lift = palette.pitch - PageRuling.ruleOffset(palette)
        var stale = false
        for grid in grids {
            let span = grid.layout.source.span
            guard span.first < map.lines.count, let top = textView.lineTop(for: map.lines[span.first].range) else {
                grid.isHidden = true; continue
            }
            grid.isHidden = false
            if grid.layout.width != width { stale = true }
            // Under text with no blank line between, the header line is a ruled line taller
            // (`MarkdownStyler.tableLeadingGap`) and the grid starts that much lower.
            let gap = textView.styler.tableLeadingGap(span)
            grid.place(tableOrigin: CGPoint(x: textLeft, y: ((top + gap - lift) * 2).rounded() / 2))
        }
        return stale
    }

    /// The selection moved. The block under the caret shows selected; a table the selection is
    /// in, or has just left, is laid out again (a cell shows its markup only under the caret)
    /// and draws the caret and the selection, which the text view cannot show in hidden lines.
    func selectionChanged() {
        select(line: textView.blockUnderCaret?.index)
        guard !grids.isEmpty else { selectionWasInTable = false; return }
        if textView.styler.isProcessingEdit {
            // Mid-edit the tables are about to be laid out anyway; look again once it is through.
            DispatchQueue.main.async { [weak self] in self?.selectionChanged() }
            return
        }
        let selection = textView.markdownSelection
        let inTable = grids.contains { selection.location <= $0.layout.source.end && selection.upperBound >= $0.layout.source.start }
        if inTable || selectionWasInTable {
            textView.refreshOverlays()
            for grid in grids { grid.selectionChanged() }
        }
        selectionWasInTable = inTable
    }

    /// The keys came to the note or left it: the grids' carets follow.
    func focusChanged() {
        for grid in grids { grid.selectionChanged() }
    }

    private func grid(for span: BlockMap.TableSpan) -> TableGridView? {
        grids.first { $0.layout.source.span == span }
    }

    /// Up or down a line from a caret in a table, by the grid; nil when that leaves the table.
    func tableOffset(from offset: Int, movingBy delta: Int, table span: BlockMap.TableSpan) -> Int? {
        grid(for: span)?.layout.offset(from: offset, movingBy: delta)
    }

    /// Where a caret coming onto a table from the line above (`fromTop`) or below lands: in
    /// the first or last row, under the place on the page it left.
    func tableEntry(table span: BlockMap.TableSpan, fromTop: Bool, leaving offset: Int) -> Int? {
        guard let grid = grid(for: span) else { return nil }
        let layout = grid.layout
        return layout.entry(row: fromTop ? 0 : layout.rowCount - 1, x: caretX(at: offset) - grid.tableOrigin.x, fromTop: fromTop)
    }

    /// How far across the page a caret at `offset` in the note's ordinary text stands.
    private func caretX(at offset: Int) -> CGFloat {
        let text = textView.markdownText
        if offset < text.length, text.character(at: offset) != 0x0A,
           let rect = textView.characterRect(for: NSRange(location: offset, length: 1)) { return rect.minX }
        if offset > 0, offset <= text.length, text.character(at: offset - 1) != 0x0A,
           let rect = textView.characterRect(for: NSRange(location: offset - 1, length: 1)) { return rect.maxX }
        return textLeft
    }

    /// The caret's bar on the page (the text view's coordinates) for a place in a table's cell;
    /// nil for a place that is in no cell.
    func gridCaretRect(for offset: Int) -> CGRect? {
        for grid in grids where !grid.isHidden {
            if let bar = grid.layout.caretBar(for: offset, palette: textView.palette) {
                return bar.offsetBy(dx: grid.tableOrigin.x, dy: grid.tableOrigin.y)
            }
        }
        return nil
    }

    /// The rectangles on the page a selection inside one cell covers; nil when it is not one.
    func gridSelectionRects(for range: NSRange) -> [CGRect]? {
        for grid in grids where !grid.isHidden {
            guard grid.layout.source.position(of: range.location) != nil else { continue }
            return grid.layout.selectionRects(for: range).map { $0.offsetBy(dx: grid.tableOrigin.x, dy: grid.tableOrigin.y) }
        }
        return nil
    }

    /// The table under a point of the page and the cell there, with the place in the note a
    /// caret put at the point would take (nil for a cell the row has not got yet).
    func tablePlace(at point: CGPoint) -> (first: Int, row: Int, column: Int, offset: Int?)? {
        for grid in grids where !grid.isHidden {
            let local = CGPoint(x: point.x - grid.tableOrigin.x, y: point.y - grid.tableOrigin.y)
            guard let cell = grid.layout.cell(at: local) else { continue }
            return (grid.layout.source.span.first, cell.row, cell.column, grid.layout.offset(at: local, row: cell.row, column: cell.column))
        }
        return nil
    }

    // MARK: Moving a picture to another line

    /// Where a dragged picture would land: before line `gap`, and the height on the page (in
    /// the text view's coordinates) at which that gap lies.
    struct DropGap: Equatable {
        var gap: Int
        var y: CGFloat
    }

    /// The gap nearest `point` that the picture on line `index` may be dropped into: the one
    /// above the line under the pointer or the one below it, whichever half the pointer is in,
    /// moved to the nearest gap that will take a picture (`blockMayLand`) when that one will
    /// not. Nil where a drop would leave the picture on its own line.
    func dropGap(at point: CGPoint, moving index: Int) -> DropGap? {
        let lines = textView.styler.blockMap.lines
        // The note's empty last line has no layout fragment of its own.
        let laidOut = lines.count > 1 && lines[lines.count - 1].range.length == 0 ? lines.count - 1 : lines.count
        guard laidOut > 0, index < lines.count else { return nil }
        func top(_ i: Int) -> CGFloat? { textView.fragmentRect(for: lines[i].range)?.minY }
        func height(of gap: Int) -> CGFloat? {
            if gap < laidOut { return top(gap) }
            // After the last line of text: under it, and under the picture or card it may carry.
            let last = lines[laidOut - 1]
            guard let bottom = textView.lineBottom(for: last.range) else { return nil }
            let hanging = overlays.values.first { $0.lineIndex == last.index }.map { $0.view.frame.maxY + 6 } ?? 0
            return max(bottom, hanging)
        }
        // The last line whose top is at or above the pointer.
        var low = 0, high = laidOut - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if let t = top(mid), t <= point.y { low = mid } else { high = mid - 1 }
        }
        guard let frame = textView.fragmentRect(for: lines[low].range) else { return nil }
        let bottom = low + 1 < laidOut ? (top(low + 1) ?? frame.maxY) : frame.maxY
        var gap = point.y < (frame.minY + bottom) / 2 ? low : low + 1
        if !textView.blockMayLand(atGap: gap) {
            var up = gap - 1, down = gap + 1
            while up >= 0, !textView.blockMayLand(atGap: up) { up -= 1 }
            while down <= lines.count, !textView.blockMayLand(atGap: down) { down += 1 }
            let above = up >= 0 ? height(of: up) : nil
            let below = down <= lines.count ? height(of: textView.settledGap(down)) : nil
            switch (above, below) {
            case let (a?, b?): gap = point.y - a <= b - point.y ? up : down
            case (_?, nil): gap = up
            case (nil, _?): gap = down
            default: return nil
            }
        }
        gap = textView.settledGap(gap)
        guard gap != index, gap != index + 1, let y = height(of: gap) else { return nil }
        return DropGap(gap: gap, y: y)
    }

    #if canImport(AppKit)
    /// The Mac's drag: the picture being moved, where it would land, the bar that marks the
    /// place, the small copy of the picture that follows the pointer, and the timer that
    /// scrolls the note while the pointer is held near its top or bottom.
    private var moveKey: Key?
    private var moveTarget: DropGap?
    private var dropIndicator: NSView?
    private var moveGhost: NSImageView?
    private var moveScroller: Timer?

    /// A drag on a picture's body has begun. False when the note cannot be edited.
    private func beginMove(key: Key) -> Bool {
        guard moveKey == nil, textView.isEditable, let overlay = overlays[key],
              let iv = overlay.view as? ResizableImageView else { return false }
        moveKey = key
        iv.alphaValue = 0.45
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = textView.palette.accent.cgColor
        bar.layer?.cornerRadius = 1.5
        bar.isHidden = true
        textView.addSubview(bar)
        dropIndicator = bar
        if let image = iv.imageView.image {
            let scale = min(1, 150 / max(1, iv.frame.width, iv.frame.height))
            let ghost = NSImageView(frame: NSRect(x: 0, y: 0, width: (iv.frame.width * scale).rounded(),
                                                  height: (iv.frame.height * scale).rounded()))
            ghost.image = image
            ghost.imageScaling = .scaleProportionallyUpOrDown
            ghost.wantsLayer = true
            ghost.layer?.cornerRadius = 4
            ghost.layer?.masksToBounds = true
            ghost.alphaValue = 0.85
            textView.addSubview(ghost)
            moveGhost = ghost
        }
        // In the common modes, so it also fires while the mouse is being tracked.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollWhileMoving() }
        }
        RunLoop.main.add(timer, forMode: .common)
        moveScroller = timer
        trackMove()
        return true
    }

    /// The pointer moved, or the note scrolled under it: mark the gap the picture would land in.
    private func trackMove() {
        guard let key = moveKey, let overlay = overlays[key], let window = textView.window else { return }
        let point = textView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        moveTarget = dropGap(at: point, moving: overlay.lineIndex)
        if let target = moveTarget {
            // On the rule the line above the gap is written on, where the page has ruling.
            let palette = textView.palette
            let y = target.y - (palette.pitch - PageRuling.ruleOffset(palette))
            dropIndicator?.frame = NSRect(x: textLeft, y: y - 1.5, width: availableWidth(), height: 3)
        }
        dropIndicator?.isHidden = moveTarget == nil
        moveGhost?.setFrameOrigin(NSPoint(x: point.x + 10, y: point.y + 12))
    }

    /// Held within a few lines of the page's top or bottom (or past it), the pointer scrolls the
    /// note, faster the further it goes, so a picture can be carried beyond what is in view.
    private func scrollWhileMoving() {
        guard moveKey != nil, let window = textView.window, let scroll = textView.enclosingScrollView,
              let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let visible = clip.bounds
        let y = clip.convert(window.mouseLocationOutsideOfEventStream, from: nil).y
        let edge: CGFloat = 40
        var step: CGFloat = 0
        if y < visible.minY + edge { step = y - (visible.minY + edge) }
        else if y > visible.maxY - edge { step = y - (visible.maxY - edge) }
        guard step != 0 else { return }
        step = max(-14, min(14, step * 0.25))
        let to = max(0, min(max(0, document.frame.height - visible.height), visible.origin.y + step))
        guard abs(to - visible.origin.y) > 0.01 else { return }
        clip.scroll(to: NSPoint(x: visible.origin.x, y: to))
        scroll.reflectScrolledClipView(clip)
        trackMove()
    }

    /// The button came up (`drop`), or the picture went away mid-drag: clear the drag's marks
    /// and, on a drop into another gap, move the line there.
    private func endMove(drop: Bool) {
        guard let key = moveKey else { return }
        let target = moveTarget
        moveKey = nil
        moveTarget = nil
        moveScroller?.invalidate()
        moveScroller = nil
        dropIndicator?.removeFromSuperview()
        dropIndicator = nil
        moveGhost?.removeFromSuperview()
        moveGhost = nil
        guard let overlay = overlays[key] else { return }
        overlay.view.alphaValue = 1
        if drop, let target { textView.moveLine(overlay.lineIndex, toGap: target.gap) }
    }
    #endif

    /// Write the chosen width back into the image line as `![alt|width](path)`.
    private func commitWidth(_ width: CGFloat, key: Key) {
        guard let overlay = overlays[key], overlay.lineIndex < textView.styler.blockMap.lines.count else { return }
        let line = textView.styler.blockMap.lines[overlay.lineIndex]
        let natural = overlay.naturalSize.width
        let chosen: Double? = abs(width - natural) < 4 ? nil : Double(min(width, natural))
        let replacement: String
        switch line.kind {
        case .imageLine(let rawAlt, let path):
            replacement = BlockMap.imageLine(alt: BlockMap.imageAlt(rawAlt).alt, width: chosen, path: path)
        case .fileLine(let rawName, let path):
            replacement = BlockMap.fileLine(name: BlockMap.imageAlt(rawName).alt, width: chosen, path: path)
        default: return
        }
        guard replacement != line.text else { return }
        textView.replace(line.range, with: replacement)
    }

    /// Show the markdown behind an overlay and put the caret at its end.
    private func revealLine(forKey key: Key) {
        guard let overlay = overlays[key], overlay.lineIndex < textView.styler.blockMap.lines.count else { return }
        let index = overlay.lineIndex
        textView.styler.forceReveal(line: index)
        let line = textView.styler.blockMap.lines[index]
        focusTextView()
        textView.markdownSelection = NSRange(location: line.range.location + line.range.length, length: 0)
        textView.scrollRangeToVisible(line.range)
    }
}

/// A picture or card that shows as selected (outlined in the accent colour) while the caret
/// rests on its line.
@MainActor
protocol SelectableOverlayView: AnyObject {
    var isSelected: Bool { get set }
}

#if canImport(AppKit)

/// A LinkPresentation card with a discreet copy button that appears on hover.
final class LinkCardView: NSView, SelectableOverlayView {
    let linkView: LPLinkView
    private let copyButton = NSButton()
    private let revealButton = NSButton()
    private let url: URL
    private var trackingArea: NSTrackingArea?
    var onReveal: (() -> Void)?
    /// The context menu's Show as Text: the line is rewritten as `<url>`.
    var onShowAsText: (() -> Void)?
    var selectionColor: NSColor = .controlAccentColor
    /// Outlined in the accent colour while the caret rests on the card's line.
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            layer?.borderWidth = isSelected ? 2 : 0
            layer?.borderColor = selectionColor.cgColor
        }
    }

    init(url: URL) {
        self.url = url
        linkView = LPLinkView(url: url)
        super.init(frame: NSRect(x: 0, y: 0, width: OverlayController.linkCardMaxWidth, height: OverlayController.linkCardHeight))
        wantsLayer = true
        layer?.cornerRadius = 12
        linkView.frame = bounds
        linkView.autoresizingMask = [.width, .height]
        addSubview(linkView)
        copyButton.bezelStyle = .accessoryBarAction
        copyButton.isBordered = false
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy link")
        copyButton.contentTintColor = .white
        copyButton.wantsLayer = true
        copyButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        copyButton.layer?.cornerRadius = 6
        copyButton.frame = NSRect(x: bounds.maxX - 30, y: bounds.maxY - 30, width: 24, height: 24)
        copyButton.autoresizingMask = [.minXMargin, .minYMargin]
        copyButton.target = self
        copyButton.action = #selector(copyLink)
        copyButton.toolTip = "Copy link"
        copyButton.isHidden = true
        addSubview(copyButton)
        revealButton.bezelStyle = .accessoryBarAction
        revealButton.isBordered = false
        revealButton.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "Show the link")
        revealButton.contentTintColor = .white
        revealButton.wantsLayer = true
        revealButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        revealButton.layer?.cornerRadius = 6
        revealButton.frame = NSRect(x: bounds.maxX - 58, y: bounds.maxY - 30, width: 24, height: 24)
        revealButton.autoresizingMask = [.minXMargin, .minYMargin]
        revealButton.target = self
        revealButton.action = #selector(reveal)
        revealButton.toolTip = url.absoluteString
        revealButton.isHidden = true
        addSubview(revealButton)
    }

    @objc private func reveal() { onReveal?() }
    @objc private func showAsText() { onShowAsText?() }

    /// A right click anywhere on the card is ours, not the link view's (which would
    /// show its own menu or none): the menu offers the copy, the text form and the markdown.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           let superview, bounds.contains(convert(point, from: superview)) {
            return self
        }
        return super.hitTest(point)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy Link", action: #selector(copyLink), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show as Text", action: #selector(showAsText), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Markdown", action: #selector(reveal), keyEquivalent: "").target = self
        return menu
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func copyLink() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
        copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy link")
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { copyButton.isHidden = false; revealButton.isHidden = false }
    override func mouseExited(with event: NSEvent) { copyButton.isHidden = true; revealButton.isHidden = true }
}

/// An image with hover badges: a resize grip (bottom-right, drag to scale), a
/// copy badge, a Markup badge and a path badge (top-right; the tooltip shows the file, a
/// click reveals the markdown). A click selects the picture for ⌘C; a right click
/// offers the same in a menu; a drag anywhere else on it carries it to another line.
class ResizableImageView: NSView, SelectableOverlayView {
    let imageView = NSImageView()
    let path: String
    var onResize: ((CGFloat) -> Void)?
    var onReveal: (() -> Void)?
    /// Copies the picture to the clipboard; false when the file could not be read.
    var onCopy: (() -> Bool)?
    var onShowInFinder: (() -> Void)?
    /// Opens the picture in the system's Markup editor.
    var onMarkUp: (() -> Void)?
    var onSelect: (() -> Void)?
    /// A drag on the picture's body moves it to another line: `onMoveBegan` once the pointer
    /// has gone a few points from the press (false refuses the drag), `onMoveDragged` as it
    /// travels, `onMoveEnded` when the button comes up.
    var onMoveBegan: (() -> Bool)?
    var onMoveDragged: (() -> Void)?
    var onMoveEnded: (() -> Void)?
    /// Where the button went down on the picture's body (window coordinates), until it comes
    /// up or the drag is refused.
    private var pressPoint: NSPoint?
    private var isMoving = false
    private var dragStart: (point: NSPoint, width: CGFloat)?
    private var trackingArea: NSTrackingArea?
    let resizeBadge = BadgeView(symbol: "arrow.up.left.and.arrow.down.right")
    let pathBadge = BadgeView(symbol: "doc.text")
    let copyBadge = BadgeView(symbol: "doc.on.doc")
    private let markupBadge = BadgeView(symbol: "pencil.tip.crop.circle")
    /// The hover badges; the Markup one only where the system has the editor. An attached
    /// file's view (`FileAttachmentView`) has its own set.
    var badges: [BadgeView] {
        PictureMarkup.isAvailable ? [resizeBadge, pathBadge, copyBadge, markupBadge] : [resizeBadge, pathBadge, copyBadge]
    }

    /// Outlined in the accent colour while selected (set by the overlay controller).
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            layer?.borderWidth = isSelected ? 2 : 0.5
            layer?.borderColor = isSelected ? selectionColor.cgColor : NSColor.black.withAlphaComponent(0.15).cgColor
        }
    }
    var selectionColor: NSColor = .controlAccentColor
    /// The longest side, in pixels, the bitmap shown covers; 0 while decoding.
    var decodedPixels: CGFloat = 0

    /// `image` may be nil while the picture is decoded; `size` reserves its frame.
    init(image: NSImage?, size: NSSize, path: String) {
        self.path = path
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.15).cgColor
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]
        imageView.frame = bounds
        addSubview(imageView)
        for badge in badges { badge.isHidden = true; addSubview(badge) }
        markupBadge.toolTip = "Markup"
        markupBadge.onClick = { [weak self] in self?.markUp(nil) }
        resizeBadge.toolTip = "Drag to resize"
        pathBadge.toolTip = path
        pathBadge.onClick = { [weak self] in self?.onReveal?() }
        copyBadge.toolTip = "Copy image"
        copyBadge.onClick = { [weak self] in self?.copy(nil) }
        layoutBadges()
        updateTrackingAreas()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func layoutBadges() {
        resizeBadge.frame = NSRect(x: bounds.maxX - 28, y: bounds.minY + 6, width: 22, height: 22)
        pathBadge.frame = NSRect(x: bounds.maxX - 28, y: bounds.maxY - 28, width: 22, height: 22)
        copyBadge.frame = NSRect(x: bounds.maxX - 56, y: bounds.maxY - 28, width: 22, height: 22)
        markupBadge.frame = NSRect(x: bounds.maxX - 84, y: bounds.maxY - 28, width: 22, height: 22)
    }

    // MARK: Copying

    /// ⌘C (with the picture selected), the copy badge or the menu.
    @objc func copy(_ sender: Any?) {
        guard onCopy?() == true else { NSSound.beep(); return }
        copyBadge.symbol = "checkmark"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.copyBadge.symbol = "doc.on.doc" }
    }

    @objc private func markUp(_ sender: Any?) { onSelect?(); onMarkUp?() }
    @objc func showInFinder(_ sender: Any?) { onShowInFinder?() }
    @objc func revealMarkdown(_ sender: Any?) { onReveal?() }

    override func menu(for event: NSEvent) -> NSMenu? {
        onSelect?()
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy Image", action: #selector(copy(_:)), keyEquivalent: "").target = self
        if PictureMarkup.isAvailable {
            menu.addItem(withTitle: "Markup", action: #selector(markUp(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Show in Finder", action: #selector(showInFinder(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Markdown", action: #selector(revealMarkdown(_:)), keyEquivalent: "").target = self
        return menu
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutBadges()
        updateTrackingAreas()
    }

    private var handleRect: NSRect { NSRect(x: bounds.maxX - 32, y: bounds.minY, width: 32, height: 32) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(handleRect, cursor: NSCursor.frameResize(position: .bottomRight, directions: .all))
    }

    private func setBadgesHidden(_ hidden: Bool) {
        for badge in badges { badge.isHidden = hidden }
    }

    override func mouseEntered(with event: NSEvent) { setBadgesHidden(false) }
    override func mouseExited(with event: NSEvent) {
        if dragStart == nil { setBadgesHidden(true) }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard handleRect.contains(p) else {
            // A click on the picture selects it (for ⌘C); a second click, like the
            // text's own, just keeps it selected. A drag from here moves it.
            onSelect?()
            pressPoint = event.locationInWindow
            return
        }
        dragStart = (convert(event.locationInWindow, to: nil), frame.width)
    }

    override func mouseDragged(with event: NSEvent) {
        if let press = pressPoint {
            let now = event.locationInWindow
            if !isMoving, hypot(now.x - press.x, now.y - press.y) > 4 {
                if onMoveBegan?() == true {
                    isMoving = true
                    NSCursor.closedHand.push()
                } else {
                    pressPoint = nil
                }
            }
            if isMoving { onMoveDragged?() }
            return
        }
        guard let start = dragStart, let image = imageView.image else { return }
        let now = convert(event.locationInWindow, to: nil)
        let width = max(80, start.width + (now.x - start.point.x))
        let aspect = image.size.height / max(1, image.size.width)
        setFrameSize(NSSize(width: width, height: (width * aspect).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        if isMoving {
            // Nothing after the call: a move takes this view off the page and puts a new one
            // on the picture's new line.
            isMoving = false
            pressPoint = nil
            NSCursor.pop()
            onMoveEnded?()
            return
        }
        pressPoint = nil
        guard dragStart != nil else { super.mouseUp(with: event); return }
        dragStart = nil
        onResize?(frame.width)
    }

    /// A translucent rounded square with a white SF Symbol.
    final class BadgeView: NSView {
        var onClick: (() -> Void)?
        private let symbolView = NSImageView()
        var symbol: String {
            didSet {
                let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                symbolView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            }
        }
        init(symbol: String) {
            self.symbol = symbol
            super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
            layer?.cornerRadius = 5
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            symbolView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            symbolView.contentTintColor = .white
            symbolView.frame = bounds
            symbolView.autoresizingMask = [.width, .height]
            addSubview(symbolView)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func mouseDown(with event: NSEvent) {
            if let onClick { onClick() } else { super.mouseDown(with: event) }
        }
        override func mouseDragged(with event: NSEvent) { if onClick == nil { superview?.mouseDragged(with: event) } }
        override func mouseUp(with event: NSEvent) { if onClick == nil { superview?.mouseUp(with: event) } }
    }
}
#endif
