import Testing
import Foundation
@testable import FoolscapCore
@testable import FoolscapStore
@testable import FoolscapEditor
@testable import FoolscapReference

@Suite struct ReferenceCoverTests {
    /// The look a title derives is fixed for good: it is what every device draws, and a
    /// change here would recolour every uncustomised cover on the shelf.
    @Test func derivedLooksAreStable() {
        let expected: [(String, CoverCloth, CoverPattern)] = [
            ("Recipes", .rust, .chevron), ("Packing List", .charcoal, .chevron), ("Home Network", .charcoal, .dots),
            ("Boiler Manual", .ochre, .herringbone), ("Car", .navy, .plain), ("Garden", .moss, .pinstripe),
            ("Backups", .ochre, .grid), ("Work Onboarding", .plum, .chevron),
        ]
        for (title, cloth, pattern) in expected {
            let d = ReferenceCover.derived(title: title)
            #expect(d.cloth == cloth && d.pattern == pattern, "\(title)")
        }
    }

    @Test func derivationIgnoresCaseSpacingAndAccentForm() {
        let a = ReferenceCover.derived(title: "Café Notes")
        #expect(ReferenceCover.derived(title: "  café notes ") == a)
        #expect(ReferenceCover.derived(title: "Cafe\u{301} Notes") == a)
    }

    @Test func stableHashIsFNV1a() {
        #expect(StableHash.fnv1a("2026-11-23") == 0xd375083368303124)
        #expect(StableHash.fnv1a("") == 0xcbf29ce484222325)
    }

    @Test func monograms() {
        #expect(ReferenceCover.monogram("Recipes") == "R")
        #expect(ReferenceCover.monogram("work projects 2026") == "WP")
        #expect(ReferenceCover.monogram("— ? —") == "·")
    }

    @Test func choicesOverrideTheDerivedLook() {
        let cover = ReferenceCover.resolve(title: "Recipes", choice: CoverChoice(symbol: "fork.knife", cloth: .teal))
        #expect(cover.cloth == .teal && cover.pattern == .chevron && cover.symbol == "fork.knife" && cover.monogram == "R")
    }
}

@Suite struct ReferenceCoversFileTests {
    @Test func roundTripsAndKeepsUnknownKeys() throws {
        let raw = #"{"covers":{"A.md":{"cloth":"teal","shelf":"top"},"B.md":{"symbol":"car.fill"}},"format":1,"order":["B.md","A.md"]}"#
        var doc = ReferenceCovers.decode(Data(raw.utf8))
        #expect(ReferenceCovers.choices(in: doc)["A.md"] == CoverChoice(cloth: .teal))
        doc = ReferenceCovers.setting(CoverChoice(pattern: .dots), for: "A.md", in: doc)
        let back = ReferenceCovers.decode(try ReferenceCovers.encode(doc))
        #expect(ReferenceCovers.choices(in: back)["A.md"] == CoverChoice(pattern: .dots))
        #expect(back["order"] == .array([.string("B.md"), .string("A.md")]))
        #expect(back["covers"]?.object?["A.md"]?.object?["shelf"] == .string("top"))
        // An empty choice drops the entry once nothing else is in it.
        let cleared = ReferenceCovers.setting(CoverChoice(), for: "B.md", in: back)
        #expect(!ReferenceCovers.hasEntry("B.md", in: cleared))
    }

    @Test func encodingIsByteStable() throws {
        var doc: ReferenceCovers.Document = [:]
        doc = ReferenceCovers.setting(CoverChoice(symbol: "leaf.fill", cloth: .moss), for: "Garden.md", in: doc)
        doc = ReferenceCovers.setting(CoverChoice(cloth: .navy), for: "Car.md", in: doc)
        let once = try ReferenceCovers.encode(doc)
        #expect(try ReferenceCovers.encode(ReferenceCovers.decode(once)) == once)
    }

    @Test func aFolderTakesItsEntriesAlong() {
        var doc: ReferenceCovers.Document = [:]
        doc = ReferenceCovers.setting(CoverChoice(cloth: .teal), for: "Cooking/Recipes.md", in: doc)
        doc = ReferenceCovers.setting(CoverChoice(cloth: .navy), for: "Cooking/Baking/Bread.md", in: doc)
        // The folder's name begins this note's, but it is not in the folder.
        doc = ReferenceCovers.setting(CoverChoice(cloth: .moss), for: "Cookingware.md", in: doc)
        let moved = ReferenceCovers.movingFolder("Cooking", to: "Home/Kitchen", in: doc)
        #expect(ReferenceCovers.choices(in: moved) == ["Home/Kitchen/Recipes.md": CoverChoice(cloth: .teal),
                                                       "Home/Kitchen/Baking/Bread.md": CoverChoice(cloth: .navy),
                                                       "Cookingware.md": CoverChoice(cloth: .moss)])
        let binned = ReferenceCovers.removingFolder("Home/Kitchen", in: moved)
        #expect(ReferenceCovers.choices(in: binned) == ["Cookingware.md": CoverChoice(cloth: .moss)])
    }

    @Test func unknownNamesReadAsDerived() {
        let doc = ReferenceCovers.decode(Data(#"{"covers":{"A.md":{"cloth":"tartan","pattern":"paisley"}}}"#.utf8))
        #expect(ReferenceCovers.choices(in: doc)["A.md"] == CoverChoice())
    }
}

/// A note's pictures are linked from its own folder, so filing it elsewhere rewrites them.
@Suite struct RelativeLinksTests {
    @Test func linksAreWrittenFromTheNotesOwnFolder() {
        #expect(RelativeLinks.link(from: "Reference/Recipes.md", to: "Attachments/misc/a.png") == "../Attachments/misc/a.png")
        #expect(RelativeLinks.link(from: "Reference/Cooking/Recipes.md", to: "Attachments/misc/a.png") == "../../Attachments/misc/a.png")
        #expect(RelativeLinks.link(from: "Tasks.md", to: "Attachments/misc/a.png") == "Attachments/misc/a.png")
        #expect(RelativeLinks.link(from: "Reference/A/n.md", to: "Reference/A/pics/a.png") == "pics/a.png")
        #expect(RelativeLinks.target(of: "../Attachments/misc/a.png", in: "Reference/Recipes.md") == "Attachments/misc/a.png")
        #expect(RelativeLinks.target(of: "https://example.com/a.png", in: "Reference/Recipes.md") == nil)
        #expect(RelativeLinks.target(of: "/tmp/a.png", in: "Reference/Recipes.md") == nil)
        // Out of the notebook altogether: not ours to follow.
        #expect(RelativeLinks.target(of: "../../a.png", in: "Reference/Recipes.md") == nil)
    }

    @Test func aFiledNotesPicturesAreRelinked() {
        let text = """
        # Recipes

        ![dal|300](../Attachments/misc/dal.png)

        ```
        ![not this](../Attachments/misc/x.png)
        ```
        ![web](https://example.com/a.png)
        See ![inline](../Attachments/misc/y.png) here.

        """
        let filed = RelativeLinks.relinked(text, noteMovedFrom: "Reference/Recipes.md", to: "Reference/Cooking/Recipes.md")
        #expect(filed == text.replacingOccurrences(of: "![dal|300](../Attachments", with: "![dal|300](../../Attachments"))
        // And out again.
        #expect(RelativeLinks.relinked(filed, noteMovedFrom: "Reference/Cooking/Recipes.md", to: "Reference/Recipes.md") == text)
        // A rename in place changes nothing.
        #expect(RelativeLinks.relinked(text, noteMovedFrom: "Reference/Recipes.md", to: "Reference/Cooking.md") == text)
    }

    @Test func aPictureThatMovedWithItsFolderIsFollowed() {
        let text = "![a](pics/a.png)\n![b](../../Attachments/misc/b.png)\n"
        let moved = RelativeLinks.relinked(text, noteMovedFrom: "Reference/A/n.md", to: "Reference/B/A/n.md",
                                           folder: ("Reference/A", "Reference/B/A"))
        #expect(moved == "![a](pics/a.png)\n![b](../../../Attachments/misc/b.png)\n")
        // The note alone moved: the picture stayed where it was.
        #expect(RelativeLinks.relinked("![a](pics/a.png)\n", noteMovedFrom: "Reference/A/n.md", to: "Reference/n.md") == "![a](A/pics/a.png)\n")
    }

    /// A picture pasted into a filed note goes to the notebook's `Attachments/`, not to
    /// one inside `Reference/`, and is linked from the note's depth.
    @Test @MainActor func aFiledNotesNewPicturesGoToTheNotebooksAttachments() {
        let root = URL(fileURLWithPath: "/tmp/notebook")
        func document(_ path: String) -> NoteDocument { NoteDocument(path: path, url: root.appendingPathComponent(path), day: nil) }
        let file = root.appendingPathComponent("Attachments/misc/a.png")
        for path in ["Reference/Recipes.md", "Reference/Cooking/Recipes.md", "Reference/Cooking/Baking/Bread/Loaf.md"] {
            let doc = document(path)
            #expect(AttachmentImporter.attachmentsDirectory(for: doc).path == root.appendingPathComponent("Attachments/misc").path)
            #expect(RelativeLinks.target(of: AttachmentImporter.relativePath(for: file, document: doc), in: path) == "Attachments/misc/a.png")
        }
        #expect(AttachmentImporter.relativePath(for: file, document: document("Reference/Recipes.md")) == "../Attachments/misc/a.png")
        #expect(AttachmentImporter.relativePath(for: file, document: document("Reference/Cooking/Recipes.md")) == "../../Attachments/misc/a.png")
    }
}

@Suite(.serialized) @MainActor struct ReferenceSectionTests {
    private func makeSection() async throws -> (ReferenceSection, NotebookLibrary, NotesFolder) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-reference-\(UUID().uuidString)")
        let folder = NotesFolder(root: tmp)
        try folder.ensureLayout()
        let library = try NotebookLibrary(folder: folder, indexPath: TestIndex.path)
        library.indexesReference = true
        let defaults = UserDefaults(suiteName: "foolscap-reference-\(UUID().uuidString)")!
        let section = ReferenceSection(library: library, defaults: defaults)
        await section.reload()
        return (section, library, folder)
    }

    @Test func enabledUnlessSwitchedOff() {
        let defaults = UserDefaults(suiteName: "foolscap-reference-\(UUID().uuidString)")!
        #expect(ReferenceSection.isEnabled(defaults))
        defaults.set(false, forKey: ReferenceSection.enabledKey)
        #expect(!ReferenceSection.isEnabled(defaults))
    }

    @Test func createsAndOpensANote() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let path = try await section.create(title: "Packing List")
        #expect(path == "Reference/Packing List.md")
        #expect(try String(contentsOf: folder.url(forRelativePath: path), encoding: .utf8) == "# Packing List\n\n")
        #expect(section.mode == .note(path))
        #expect(section.notes.map(\.title) == ["Packing List"])
        await #expect(throws: ReferenceError.exists("Packing List")) { try await section.create(title: "packing list") }
        await #expect(throws: ReferenceError.emptyTitle) { try await section.create(title: "  ") }
    }

    @Test func importsAMarkdownFileWithThePicturesBesideIt() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("img"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: outside.appendingPathComponent("img/my boiler.png"))
        let text = "Service yearly.\r\n\r\n![boiler](img/my%20boiler.png)\r\n![web](https://example.com/a.png)\r\n![gone](img/missing.png)\r\n```\n![code](img/my%20boiler.png)\n```\n"
        let file = outside.appendingPathComponent("Boiler Manual.md")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try await section.createFolder(name: "Home")
        section.showFolder("Home")
        let path = try await section.importNote(from: file)
        #expect(path == "Reference/Home/Boiler Manual.md")
        #expect(section.mode == .note(path))
        // Headed with its title, the picture copied and linked from the note's folder; the
        // web address, the missing file and the code block left alone.
        #expect(try String(contentsOf: folder.url(forRelativePath: path), encoding: .utf8) ==
                "# Boiler Manual\n\nService yearly.\n\n![boiler](../../Attachments/misc/my-boiler.png)\n![web](https://example.com/a.png)\n![gone](img/missing.png)\n```\n![code](img/my%20boiler.png)\n```\n")
        #expect(try Data(contentsOf: folder.url(forRelativePath: "Attachments/misc/my-boiler.png")) == Data([1, 2, 3]))
        // The file read is untouched, and a second import takes the next free title and picture name.
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        let again = try await section.importNote(from: file)
        #expect(again == "Reference/Home/Boiler Manual 2.md")
        #expect(try String(contentsOf: folder.url(forRelativePath: again), encoding: .utf8).contains("](../../Attachments/misc/my-boiler-2.png)"))
    }

    @Test func importsATextBundle() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-import-\(UUID().uuidString)/Garden.textbundle")
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data([7]).write(to: bundle.appendingPathComponent("assets/bed.jpg"))
        try Data([8]).write(to: bundle.appendingPathComponent("assets/plan.pdf"))
        try "{\"version\": 2}".write(to: bundle.appendingPathComponent("info.json"), atomically: true, encoding: .utf8)
        try "# Garden\n\n![Raised bed](assets/bed.jpg \"The bed\")\n\nSee [the plan](<assets/plan.pdf>) and ![again](assets/bed.jpg).\n"
            .write(to: bundle.appendingPathComponent("text.markdown"), atomically: true, encoding: .utf8)
        let path = try await section.importNote(from: bundle)
        #expect(path == "Reference/Garden.md")
        #expect(try String(contentsOf: folder.url(forRelativePath: path), encoding: .utf8) ==
                "# Garden\n\n![Raised bed](../Attachments/misc/bed.jpg \"The bed\")\n\nSee [the plan](<../Attachments/misc/plan.pdf>) and ![again](../Attachments/misc/bed.jpg).\n")
        #expect(try Data(contentsOf: folder.url(forRelativePath: "Attachments/misc/plan.pdf")) == Data([8]))
        #expect(section.notes.map(\.title) == ["Garden"])

        let empty = bundle.deletingLastPathComponent().appendingPathComponent("Empty.textbundle")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        await #expect(throws: NoteImport.Failure.noText("Empty.textbundle")) { try await section.importNote(from: empty) }
    }

    @Test func listingSkipsDotFilesAndOtherFiles() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let dir = folder.referenceDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "# A\n".write(to: dir.appendingPathComponent("A.md"), atomically: true, encoding: .utf8)
        try "x".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try "{}".write(to: dir.appendingPathComponent(ReferenceCovers.fileName), atomically: true, encoding: .utf8)
        try "x".write(to: dir.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        await section.reload()
        #expect(section.notes.map(\.key) == ["A.md"])
    }

    @Test func renameCarriesAChosenCoverAndPinsADerivedOne() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.create(title: "Recipes")
        try await section.create(title: "Car")
        let recipes = try #require(section.notes.first { $0.title == "Recipes" })
        await section.setCover(CoverChoice(symbol: "fork.knife"), for: recipes)

        // Renamed while open, it stays open under its new name.
        section.open(path: recipes.path)
        try await section.rename(recipes, to: "Cooking")
        #expect(section.choices["Cooking.md"] == CoverChoice(symbol: "fork.knife"))
        #expect(section.choices["Recipes.md"] == nil)
        #expect(section.mode == .note("Reference/Cooking.md"))

        // An uncustomised note keeps the cloth and pattern its old title gave it.
        let car = try #require(section.notes.first { $0.title == "Car" })
        let before = section.cover(for: car)
        try await section.rename(car, to: "Vehicles")
        let vehicles = try #require(section.notes.first { $0.title == "Vehicles" })
        let after = section.cover(for: vehicles)
        #expect(after.cloth == before.cloth && after.pattern == before.pattern)
        #expect(after.monogram == "V")
    }

    @Test func aRenameOutsideTheAppKeepsTheCover() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.create(title: "Garden")
        let garden = try #require(section.notes.first)
        await section.setCover(CoverChoice(cloth: .moss, pattern: .waves), for: garden)
        try FileManager.default.moveItem(at: folder.url(forRelativePath: "Reference/Garden.md"),
                                         to: folder.url(forRelativePath: "Reference/Allotment.md"))
        await section.reload()
        #expect(section.choices["Allotment.md"] == CoverChoice(cloth: .moss, pattern: .waves))
        #expect(section.choices["Garden.md"] == nil)
    }

    @Test func removingANoteDropsItsCover() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.create(title: "Old")
        let old = try #require(section.notes.first)
        await section.setCover(CoverChoice(symbol: "car.fill"), for: old)
        try await section.remove(old, permanently: true)
        #expect(section.notes.isEmpty)
        #expect(section.choices.isEmpty)
        #expect(section.mode == .shelf)
    }

    /// Reference notes are searched in their own scope, are not Daily hits, and their
    /// checklists stay out of the Tasks tab.
    @Test func indexedWithoutTasks() async throws {
        let (section, library, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await library.createNote(atRelativePath: "Reference/Packing.md", text: "# Packing\n\n- [ ] Passport #travel\n")
        await section.reload()
        await library.rescan()
        let index = library.index
        #expect(try index.searchNotes("passport", scope: .under("Reference/")).map(\.path) == ["Reference/Packing.md"])
        #expect(try index.searchNotes("passport", scope: .notUnderAny(["Scribe/", "Highlights/", "Reference/"])).isEmpty)
        #expect(try index.tasks().isEmpty)
    }

    // MARK: Folders

    @Test func aFolderHoldsNotes() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.create(title: "Recipes")
        section.showShelf()
        let cooking = try await section.createFolder(name: "Cooking")
        #expect(cooking.key == "Cooking" && section.folders == [cooking])
        await #expect(throws: ReferenceError.folderExists("Cooking")) { try await section.createFolder(name: "cooking") }
        await #expect(throws: ReferenceError.emptyFolderName) { try await section.createFolder(name: " . ") }

        // Filed, the note takes its chosen cover along.
        let recipes = try #require(section.notes.first)
        await section.setCover(CoverChoice(symbol: "fork.knife"), for: recipes)
        try await section.move(recipes, to: "Cooking")
        #expect(section.notes.map(\.key) == ["Cooking/Recipes.md"])
        #expect(FileManager.default.fileExists(atPath: folder.url(forRelativePath: "Reference/Cooking/Recipes.md").path))
        #expect(section.choices == ["Cooking/Recipes.md": CoverChoice(symbol: "fork.knife")])
        // The top shelf shows the folder, the folder's shelf the note.
        #expect(section.shelf.isEmpty && section.shelfFolders == [cooking])
        #expect(section.previews(for: cooking).map(\.title) == ["Recipes"])
        section.showFolder("Cooking")
        #expect(section.shelf.map(\.title) == ["Recipes"] && section.shelfFolders.isEmpty)

        // A note started in the open folder is written there, and the way back from it is that folder.
        let bread = try await section.create(title: "Bread")
        #expect(bread == "Reference/Cooking/Bread.md" && section.folder == "Cooking")
        // The same title on another shelf is another note, but the two cannot share a folder.
        section.showFolder("")
        try await section.create(title: "Bread")
        let loose = try #require(section.notes.first { $0.key == "Bread.md" })
        await #expect(throws: ReferenceError.exists("Bread")) { try await section.move(loose, to: "Cooking") }
        #expect(section.mode == .note("Reference/Bread.md"))

        // Out again, cover and all.
        let filed = try #require(section.notes.first { $0.key == "Cooking/Recipes.md" })
        try await section.move(filed, to: "")
        #expect(section.choices == ["Recipes.md": CoverChoice(symbol: "fork.knife")])
        #expect(section.destinations(for: filed) == [""])
    }

    @Test func filingANoteKeepsItsPicturesAndItsDate() async throws {
        let (section, library, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await library.createNote(atRelativePath: "Reference/Dal.md", text: "# Dal\n\n![dal](../Attachments/misc/dal.png)\n")
        let written = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: folder.url(forRelativePath: "Reference/Dal.md").path)
        try await section.createFolder(name: "Cooking")
        section.showFolder("Cooking")
        try await section.createFolder(name: "Indian")
        let dal = try #require(section.notes.first)
        try await section.move(dal, to: "Cooking/Indian")
        let moved = folder.url(forRelativePath: "Reference/Cooking/Indian/Dal.md")
        #expect(try String(contentsOf: moved, encoding: .utf8) == "# Dal\n\n![dal](../../../Attachments/misc/dal.png)\n")
        // Filing is not editing: "Recent" still goes by when it was written.
        let date = try #require(try FileManager.default.attributesOfItem(atPath: moved.path)[.modificationDate] as? Date)
        #expect(abs(date.timeIntervalSince(written)) < 1)
        #expect(abs((section.notes.first?.modified ?? .distantPast).timeIntervalSince(written)) < 1)
    }

    @Test func foldersGoThreeDeep() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.createFolder(name: "A")
        section.showFolder("A")
        try await section.createFolder(name: "B")
        section.showFolder("A/B")
        try await section.createFolder(name: "C")
        section.showFolder("A/B/C")
        #expect(!section.canAddFolder)
        #expect(section.crumbs.map(\.key) == ["A", "A/B"] && section.openFolder?.name == "C")
        await #expect(throws: ReferenceError.tooDeep) { try await section.createFolder(name: "D") }

        section.showFolder("")
        let other = try await section.createFolder(name: "Other")
        let a = ReferenceFolder(key: "A")
        // A is three levels tall: there is nowhere to file it but the top shelf, where it is.
        #expect(section.destinations(for: a).isEmpty)
        await #expect(throws: ReferenceError.tooDeep) { try await section.moveFolder(a, into: "Other") }
        await #expect(throws: ReferenceError.intoItself) { try await section.moveFolder(a, into: "A/B") }
        // Other fits in A and in A/B, not in A/B/C.
        #expect(section.destinations(for: other) == ["A", "A/B"])
        try await section.moveFolder(other, into: "A/B")
        #expect(section.folders.map(\.key) == ["A", "A/B", "A/B/C", "A/B/Other"])

        // A fourth level made by hand is left alone: neither its folder nor its notes are listed.
        try FileManager.default.createDirectory(at: folder.url(forRelativePath: "Reference/A/B/C/D"), withIntermediateDirectories: true)
        try "# Deep\n".write(to: folder.url(forRelativePath: "Reference/A/B/C/D/Deep.md"), atomically: true, encoding: .utf8)
        try "# Fine\n".write(to: folder.url(forRelativePath: "Reference/A/B/C/Fine.md"), atomically: true, encoding: .utf8)
        await section.reload()
        #expect(section.notes.map(\.key) == ["A/B/C/Fine.md"])
        #expect(section.folders.map(\.key) == ["A", "A/B", "A/B/C", "A/B/Other"])
    }

    @Test func aFolderRenamedOrBinnedTakesItsNotesAndCoversAlong() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.createFolder(name: "Home")
        section.showFolder("Home")
        try await section.create(title: "Boiler")
        let boiler = try #require(section.notes.first)
        await section.setCover(CoverChoice(cloth: .rust), for: boiler)

        // Renamed with one of its notes open: the note stays open, where it now is.
        try await section.renameFolder(ReferenceFolder(key: "Home"), to: "House")
        #expect(section.folders.map(\.key) == ["House"])
        #expect(section.mode == .note("Reference/House/Boiler.md") && section.folder == "House")
        #expect(section.choices == ["House/Boiler.md": CoverChoice(cloth: .rust)])

        try await section.removeFolder(ReferenceFolder(key: "House"), permanently: true)
        #expect(section.notes.isEmpty && section.folders.isEmpty && section.choices.isEmpty)
        #expect(section.mode == .shelf && section.folder == "")
        #expect(!FileManager.default.fileExists(atPath: folder.url(forRelativePath: "Reference/House").path))
    }

    @Test func aFolderRenamedOutsideTheAppKeepsItsCovers() async throws {
        let (section, _, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await section.createFolder(name: "Home")
        section.showFolder("Home")
        try await section.create(title: "Boiler")
        try await section.create(title: "Network")
        for note in section.notes {
            await section.setCover(CoverChoice(cloth: note.title == "Boiler" ? .rust : .navy), for: note)
        }
        try FileManager.default.moveItem(at: folder.url(forRelativePath: "Reference/Home"), to: folder.url(forRelativePath: "Reference/House"))
        await section.reload()
        #expect(section.choices == ["House/Boiler.md": CoverChoice(cloth: .rust), "House/Network.md": CoverChoice(cloth: .navy)])
        // The folder that was open is gone: the shelf is back at the top.
        #expect(section.mode == .shelf && section.folder == "")
    }

    @Test func notesInFoldersAreIndexedAndFiltered() async throws {
        let (section, library, folder) = try await makeSection()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try await library.createNote(atRelativePath: "Reference/Travel/Lists/Packing.md", text: "# Packing\n\n- [ ] Passport #travel\n")
        await library.rescan()
        #expect(try library.index.searchNotes("passport", scope: .under("Reference/")).map(\.path) == ["Reference/Travel/Lists/Packing.md"])
        #expect(try library.index.tasks().isEmpty)
        await section.reload()
        #expect(section.folders.map(\.key) == ["Travel", "Travel/Lists"])
        #expect(section.shelf.isEmpty && section.shelfFolders.map(\.key) == ["Travel"])
        // A filter looks through the folders under the open one, and says where a match is.
        section.filter = "pack"
        #expect(section.shelf.map(\.key) == ["Travel/Lists/Packing.md"] && section.shelfFolders.isEmpty)
        #expect(section.trail(to: "Travel/Lists") == "Travel › Lists")
        section.filter = "lis"
        #expect(section.shelf.isEmpty && section.shelfFolders.map(\.key) == ["Travel/Lists"])
        section.showFolder("Travel")
        #expect(section.filter.isEmpty && section.trail(to: "Travel/Lists") == "Lists")
    }

    @Test func notebookFilesCarryTheFolderAndItsCovers() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-reference-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let folder = NotesFolder(root: tmp)
        try folder.ensureLayout()
        try FileManager.default.createDirectory(at: folder.referenceDirectory, withIntermediateDirectories: true)
        try "# A\n".write(to: folder.referenceDirectory.appendingPathComponent("A.md"), atomically: true, encoding: .utf8)
        try "{}".write(to: folder.referenceDirectory.appendingPathComponent(ReferenceCovers.fileName), atomically: true, encoding: .utf8)
        try "x".write(to: folder.referenceDirectory.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        let paths = NotesFolder.notebookFiles(under: tmp).map(\.relativePath)
        #expect(paths.contains("Reference/A.md"))
        #expect(paths.contains("Reference/" + ReferenceCovers.fileName))
        #expect(!paths.contains("Reference/.DS_Store"))
    }
}
