import Testing
import AppKit
@testable import FoolscapCore
@testable import FoolscapStore
@testable import FoolscapEditor

/// A marked-up picture is filed beside the original under a name of its own and the note's
/// line is pointed at it (one edit through the text view, so undo brings the unmarked picture
/// back; a view in no window has no undo manager to try that with here).
@Suite @MainActor struct PictureMarkupTests {
    private func png(_ colour: NSColor, width: Int = 40, height: Int = 30) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        colour.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    /// A scratch notebook with one picture in today's attachments.
    private func notebook() throws -> (root: URL, picture: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-markup-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Attachments/2026-12-01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Daily"), withIntermediateDirectories: true)
        let picture = folder.appendingPathComponent("shot.png")
        try png(.red).write(to: picture)
        return (root, picture)
    }

    @Test func aMarkedPictureTakesANameOfItsOwn() {
        var taken: Set<String> = []
        func name(_ original: String, _ ext: String = "png") -> String {
            let made = PictureMarkup.markedName(for: original, ext: ext) { taken.contains($0) }
            taken.insert(made)
            return made
        }
        #expect(name("shot.png") == "shot-markup.png")
        #expect(name("shot.png") == "shot-markup-2.png")
        // Marked up again: numbered, never "-markup-markup".
        #expect(name("shot-markup.png") == "shot-markup-3.png")
        #expect(name("shot-markup-2.png") == "shot-markup-4.png")
        // The editor's own format wins over the original's extension.
        #expect(name("photo.heic", "jpeg") == "photo-markup.jpeg")
        #expect(name("2026-12-01-101500.png") == "2026-12-01-101500-markup.png")
    }

    @Test func theResultIsWrittenBesideTheOriginal() throws {
        let (root, picture) = try notebook()
        defer { try? FileManager.default.removeItem(at: root) }
        let marked = png(.blue)
        #expect(PictureMarkup.write(marked, beside: picture) == "shot-markup.png")
        #expect(PictureMarkup.write(marked, beside: picture) == "shot-markup-2.png")
        #expect(try Data(contentsOf: picture.deletingLastPathComponent().appendingPathComponent("shot-markup.png")) == marked)
        // The original is left as it was, and bytes that are no picture are refused.
        #expect(try Data(contentsOf: picture) == png(.red))
        #expect(PictureMarkup.write(Data("not a picture".utf8), beside: picture) == nil)
    }

    @Test func theLineIsPointedAtTheMarkedPicture() throws {
        let (root, _) = try notebook()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "../Attachments/2026-12-01/shot.png"
        let doc = NoteDocument(path: "Daily/2026-12-01.md", url: root.appendingPathComponent("Daily/2026-12-01.md"),
                               day: DayKey("2026-12-01")!)
        doc.setText("# Day\n\n![a shot|240](\(path))\nafter\n")
        let view = MarkdownTextView(document: doc, palette: EditorPalette(theme: .classicBlack))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.overlays.sync(map: view.styler.blockMap)

        view.overlays.replacePicture(key: .init(target: "img:" + path, occurrence: 0), with: png(.blue))
        let marked = "![a shot|240](../Attachments/2026-12-01/shot-markup.png)"
        #expect(doc.text == "# Day\n\n\(marked)\nafter\n")
        // The caret rests at the end of the line, where the picture shows selected.
        #expect(view.selectedRange() == NSRange(location: 7 + (marked as NSString).length, length: 0))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Attachments/2026-12-01/shot.png").path))
    }
}
