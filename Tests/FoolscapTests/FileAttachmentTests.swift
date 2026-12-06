import Testing
import AppKit
@testable import FoolscapCore
@testable import FoolscapStore
@testable import FoolscapEditor
@testable import FoolscapSections

/// A file attached to a note (2026-12-06): a plain link alone on its line, `[Report.pdf](../Attachments/…)`,
/// that the editor shows as the file's first page or icon and every other markdown app as a link.
@Suite struct FileLineTests {
    private func kind(_ line: String) -> BlockKind { BlockMap.scan(line).lines[0].kind }

    @Test func aLinkToAFileAloneOnItsLineIsAFileLine() {
        #expect(kind("[Report.pdf](../Attachments/2026-12-06/Report.pdf)") == .fileLine(name: "Report.pdf", path: "../Attachments/2026-12-06/Report.pdf"))
        #expect(kind("  [Budget|300](Budget.xlsx)  ") == .fileLine(name: "Budget|300", path: "Budget.xlsx"))
        #expect(kind("[Deck](/Users/me/Talk.key)") == .fileLine(name: "Deck", path: "/Users/me/Talk.key"))
    }

    @Test func webLinksNotesAnchorsAndLinksInProseAreNot() {
        #expect(kind("[site](https://example.com/a.pdf)") == .plain)
        #expect(kind("[mail](mailto:someone@example.com)") == .plain)
        #expect(kind("[Recipes](Recipes.md)") == .plain)
        #expect(kind("[Top](#top)") == .plain)
        #expect(kind("[folder](Attachments/misc)") == .plain)
        #expect(kind("See [Report.pdf](Report.pdf) for more") == .plain)
        #expect(kind("![pic](a.png)") == .imageLine(alt: "pic", path: "a.png"))
    }

    @Test func theLineIsWrittenWithAnOptionalWidth() {
        #expect(BlockMap.fileLine(name: "Report.pdf", width: nil, path: "a/Report.pdf") == "[Report.pdf](a/Report.pdf)")
        #expect(BlockMap.fileLine(name: "Odd [draft].pdf", width: 300, path: "a.pdf") == "[Odd draft.pdf|300](a.pdf)")
    }

    @Test func aFileLinkFollowsItsNoteIntoAFolder() {
        let text = "# Note\n[Report.pdf](../Attachments/misc/Report.pdf)\n[site](https://example.com)\n"
        let moved = RelativeLinks.relinked(text, noteMovedFrom: "Reference/Note.md", to: "Reference/Work/Note.md")
        #expect(moved == "# Note\n[Report.pdf](../../Attachments/misc/Report.pdf)\n[site](https://example.com)\n")
    }

    @Test func theFilesNameIsWhatSearchReads() {
        #expect(NoteParser.indexableBody("[Quarterly report.pdf|300](a.pdf)") == "Quarterly report.pdf")
    }
}

/// A two-page PDF of A4 pages, written to `url`.
func writeSamplePDF(to url: URL, pages: Int = 2) {
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
    for _ in 0..<pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 60, y: 600, width: 400, height: 120))
        ctx.endPDFPage()
    }
    ctx.closePDF()
}

@Suite @MainActor struct FileAttachmentEditorTests {
    private let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Daily"), withIntermediateDirectories: true)
    }

    private func note() -> NoteDocument {
        NoteDocument(path: "Daily/2026-12-06.md", url: root.appendingPathComponent("Daily/2026-12-06.md"), day: DayKey("2026-12-06"))
    }

    @Test func anImportedFileIsCopiedUnderACleanNameAndLinkedByItsOwn() throws {
        let source = root.appendingPathComponent("My Report (final).pdf")
        writeSamplePDF(to: source)
        let doc = note()
        let lines = AttachmentImporter.importFiles([source], document: doc)
        #expect(lines == ["[My Report (final).pdf](../Attachments/2026-12-06/My-Report-final-.pdf)"])
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Attachments/2026-12-06/My-Report-final-.pdf").path))
        #expect(FileManager.default.fileExists(atPath: source.path))   // copied, never moved
        // The same file again does not overwrite the first.
        let again = AttachmentImporter.importFiles([source], document: doc)
        #expect(again == ["[My Report (final).pdf](../Attachments/2026-12-06/My-Report-final--2.pdf)"])
        // A plain folder is not attached.
        let folder = root.appendingPathComponent("Folder.d", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(AttachmentImporter.importFiles([folder], document: doc).isEmpty)
    }

    @Test func aPDFsDetailsAreItsPagesAndSize() {
        let url = root.appendingPathComponent("Two.pdf")
        writeSamplePDF(to: url)
        let info = FileAttachment.info(url)
        #expect(info.pageCount == 2)
        #expect(info.pageSize == CGSize(width: 595, height: 842))
        #expect(FileAttachment.details(info).hasPrefix("2 pages · "))
        #expect(FileAttachment.details(FileAttachment.info(root.appendingPathComponent("Gone.pdf"))) == "Not found")
        let page = FileAttachment.firstPage(url, maxPixels: 400)
        #expect(page?.height == 400)
    }

    @Test func theEditorShowsTheFileUnderItsLineAndTheCaretRestsBesideIt() throws {
        let dir = root.appendingPathComponent("Attachments/2026-12-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeSamplePDF(to: dir.appendingPathComponent("Report.pdf"))
        let doc = note()
        let line = "[Report.pdf](../Attachments/2026-12-06/Report.pdf)"
        doc.setText("# Day\n\(line)\nafter\n")
        let view = MarkdownTextView(document: doc, palette: EditorPalette(theme: .classicBlack))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 800)
        view.refreshOverlays()
        let files = view.subviews.compactMap { $0 as? FileAttachmentView }
        #expect(files.count == 1)
        #expect(files.first?.name == "Report.pdf")
        // An A4 page shown 320 pt tall, rounded up to whole ruled lines.
        #expect((view.styler.overlayHeights[1] ?? 0) >= 320)
        #expect(view.styler.isCollapsed(line: 1))
        // ⌫ at the start of the line under it takes the block away, file left in place.
        view.setSelectedRange(NSRange(location: 6 + line.count + 1, length: 0))
        view.deleteBackward(nil)
        #expect(doc.text == "# Day\nafter\n")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Report.pdf").path))
    }

    /// Resting on the block, the caret would be a speck on its 1 pt line: the outline shows instead.
    @Test func theCaretHidesWhileItRestsOnABlock() {
        let doc = note()
        let line = "[Gone.pdf](../Attachments/2026-12-06/Gone.pdf)"
        doc.setText("# Day\n\(line)\nafter\n")
        let view = MarkdownTextView(document: doc, palette: EditorPalette(theme: .classicBlack))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 800)
        view.setSelectedRange(NSRange(location: 6 + line.count, length: 0))
        #expect(view.blockUnderCaret?.index == 1)
        #expect(view.insertionPointColor == .clear)
        view.setSelectedRange(NSRange(location: 6 + line.count + 3, length: 0))   // in "after"
        #expect(view.insertionPointColor != .clear)
        // A picture's line too.
        doc.setText("# Day\n![pic](../Attachments/x.png)\nafter\n")
        view.setSelectedRange(NSRange(location: 6 + 28, length: 0))
        #expect(view.insertionPointColor == .clear)
    }

    @Test func aMissingFileStillShowsItsBlock() {
        let doc = note()
        doc.setText("# Day\n[Gone.pdf](../Attachments/2026-12-06/Gone.pdf)\n")
        let view = MarkdownTextView(document: doc, palette: EditorPalette(theme: .classicBlack))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 800)
        view.refreshOverlays()
        let file = view.subviews.compactMap { $0 as? FileAttachmentView }.first
        #expect(file != nil)
        #expect(file?.showsIcon == true)
    }

    @Test func anExportCopiesAttachedFilesBesideTheNote() throws {
        let dir = root.appendingPathComponent("Attachments/2026-12-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeSamplePDF(to: dir.appendingPathComponent("Report.pdf"))
        let out = root.appendingPathComponent("Export/Attachments", isDirectory: true)
        var copied: [URL] = []
        let text = try NoteExporter.copyingAttachments(in: "[Report.pdf](../Attachments/2026-12-06/Report.pdf)\n[web](https://example.com/x.pdf)\n",
                                                      from: root.appendingPathComponent("Daily/2026-12-06.md"), to: out, filesOut: &copied)
        #expect(text == "[Report.pdf](Attachments/Report.pdf)\n[web](https://example.com/x.pdf)\n")
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("Report.pdf").path))
    }
}
