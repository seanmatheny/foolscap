#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import ImageIO
import UniformTypeIdentifiers
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// Copies pasted, dropped or picked images into the note's Attachments folder and
/// returns the markdown to insert.
@MainActor
enum AttachmentImporter {
    static let imageTypes: [UTType] = [.png, .jpeg, .gif, .tiff, .heic, .webP, .bmp]

    /// How many folders the note sits under in the notebook: 1 for `Daily/2026-12-05.md`
    /// and `Reference/Recipes.md`, 2 for `Reference/Cooking/Recipes.md`.
    /// A document whose path is not where its file is (a throwaway one) counts as 1.
    private static func depth(of document: NoteDocument) -> Int {
        let file = document.url.path.precomposedStringWithCanonicalMapping
        guard !document.path.hasPrefix("/"), file.hasSuffix("/" + document.path) else { return 1 }
        return max(0, document.path.split(separator: "/").count - 1)
    }

    /// Directory for a note's attachments: `Attachments/<day>/` at the notebook's root,
    /// however deep the note is filed.
    static func attachmentsDirectory(for document: NoteDocument) -> URL {
        var root = document.url.deletingLastPathComponent()
        for _ in 0..<depth(of: document) { root = root.deletingLastPathComponent() }
        return root.appendingPathComponent("Attachments", isDirectory: true)
            .appendingPathComponent(document.day?.string ?? "misc", isDirectory: true)
    }

    /// The link from the note to a file in its attachments directory: `../Attachments/…`
    /// from a daily note, `../../Attachments/…` from a note in a Reference folder.
    static func relativePath(for file: URL, document: NoteDocument) -> String {
        String(repeating: "../", count: depth(of: document)) + "Attachments/\(document.day?.string ?? "misc")/\(file.lastPathComponent)"
    }

    /// Write PNG data for an image and return the markdown line.
    static func importImage(_ image: PlatformImage, document: NoteDocument, name: String? = nil) -> String? {
        #if canImport(AppKit)
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        #else
        guard let png = image.pngData() else { return nil }
        #endif
        let stamp = Self.stamp()
        let fileName = name.map { sanitise($0) } ?? "\(document.day?.string ?? "image")-\(stamp).png"
        return importData(png, fileName: fileName, document: document, alt: name ?? "screenshot")
    }

    /// Keep an image's own bytes (a photo stays a JPEG or HEIC, never re-encoded),
    /// named by the day and the time with the extension its header says.
    static func importImageData(_ data: Data, document: NoteDocument, alt: String = "photo") -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return nil }
        let ext = type.preferredFilenameExtension ?? "jpg"
        let fileName = "\(document.day?.string ?? "image")-\(stamp()).\(ext)"
        return importData(data, fileName: fileName, document: document, alt: alt)
    }

    /// Copy an existing image file, keeping its name (deduplicated).
    static func importFile(_ url: URL, document: NoteDocument) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return importData(data, fileName: sanitise(url.lastPathComponent), document: document,
                          alt: url.deletingPathExtension().lastPathComponent)
    }

    /// Copy any file (a PDF, a Word document, a Keynote package…) into the note's attachments,
    /// under a clean, unclashing name, and return its line: a plain link named with the file's own
    /// name, which the editor shows as the file's first page or icon (`BlockKind.fileLine`). The
    /// original is never moved or changed.
    static func importAttachment(_ url: URL, document: NoteDocument) -> String? {
        let dir = attachmentsDirectory(for: document)
        let fileName = sanitise(url.lastPathComponent)
        var target = dir.appendingPathComponent(fileName)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (fileName as NSString).deletingPathExtension, ext = (fileName as NSString).pathExtension
            target = dir.appendingPathComponent(ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"); n += 1
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: target)
        } catch { return nil }
        let path = relativePath(for: target, document: document)
        // A name the link line would not read back as a file (no extension) is given the copy's.
        let line = BlockMap.fileLine(name: url.lastPathComponent, width: nil, path: path)
        return BlockMap.isFileLink(path) ? line : nil
    }

    /// The line for each file: a picture's as before, anything else an attached file's. Folders
    /// that are not packages are left out.
    static func importFiles(_ urls: [URL], document: NoteDocument) -> [String] {
        urls.compactMap { url in
            if isImageFile(url) { return importFile(url, document: document) }
            guard isAttachable(url) else { return nil }
            return importAttachment(url, document: document)
        }
    }

    /// A file, or a package that reads as one (a Keynote or Pages document): never a plain folder.
    static func isAttachable(_ url: URL) -> Bool {
        guard url.isFileURL, !url.pathExtension.isEmpty,
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
        return values.isDirectory != true || values.isPackage == true
    }

    private static func importData(_ data: Data, fileName: String, document: NoteDocument, alt: String) -> String? {
        let dir = attachmentsDirectory(for: document)
        var target = dir.appendingPathComponent(fileName)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (fileName as NSString).deletingPathExtension, ext = (fileName as NSString).pathExtension
            target = dir.appendingPathComponent("\(base)-\(n).\(ext)"); n += 1
        }
        do { try FileIO.write(data, to: target) } catch { return nil }
        let cleanAlt = alt.replacingOccurrences(of: "]", with: "").replacingOccurrences(of: "\n", with: " ")
        return "![\(cleanAlt)](\(relativePath(for: target, document: document)))"
    }

    private static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "HHmmss"; return f.string(from: Date())
    }

    private static func sanitise(_ name: String) -> String {
        name.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
    }

    static func isImageFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return imageTypes.contains { type.conforms(to: $0) }
    }
}
