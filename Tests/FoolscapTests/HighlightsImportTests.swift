import Testing
import Foundation
@testable import FoolscapCore
@testable import FoolscapStore
@testable import FoolscapHighlights

/// A Kindle library in memory: books, their annotations and the text each range yields.
final class FakeExtractor: KindleExtracting, @unchecked Sendable {
    var books: [KindleBook] = []
    var annotations: [String: [KindleAnnotation]] = [:]
    /// Book id → position → paragraphs.
    var texts: [String: [Int: [String]]] = [:]
    var covers: [String: Data] = [:]
    var failures: [String: ExtractionFailure] = [:]
    var listingError: ExtractionFailure?
    var extractCalls: [String] = []
    var preparedBooks: [String] = []

    func listing() async throws -> KindleListing {
        if let listingError { throw listingError }
        return KindleListing(books: books, annotations: annotations)
    }

    func prepare(_ books: [KindleBook], progress: @Sendable @escaping (String) -> Void) async {
        preparedBooks += books.map(\.id)
    }

    func extract(_ book: KindleBook, annotations: [KindleAnnotation], wantsCover: Bool) async throws -> ExtractedBook {
        extractCalls.append(book.id)
        if let failure = failures[book.id] { throw failure }
        var highlights: [ExtractedHighlight] = []
        var empty = 0
        for a in annotations {
            guard let paragraphs = texts[book.id]?[a.start], !paragraphs.isEmpty else { empty += 1; continue }
            highlights.append(ExtractedHighlight(annotationID: a.id, paragraphs: paragraphs, note: a.note, position: a.start,
                                                 created: a.created, modified: a.modified))
        }
        return ExtractedBook(book: book, coverJPEG: wantsCover ? covers[book.id] : nil, highlights: highlights, emptyCount: empty)
    }
}

@Suite @MainActor struct HighlightsImporterTests {
    static func book(_ id: String, _ title: String, format: KindleFormat = .kfx, downloaded: Bool = true,
                     maxPosition: Int? = nil, maxLocation: Int? = nil) -> KindleBook {
        KindleBook(id: id, title: title, author: "Author \(id)", format: format, fileURL: URL(fileURLWithPath: "/tmp/\(id)"),
                   maxPosition: maxPosition, maxLocation: maxLocation, isDictionary: false, isDownloaded: downloaded)
    }
    static func annotation(_ start: Int, note: String? = nil, modified: Double = 1) -> KindleAnnotation {
        KindleAnnotation(id: "kindle.highlight-\(start)", kind: .highlight, start: start, end: start + 10,
                         created: Date(timeIntervalSince1970: 1_700_000_000), modified: Date(timeIntervalSince1970: modified), note: note)
    }

    struct Env {
        let tmp: URL
        let folder: NotesFolder
        let library: NotebookLibrary
        let extractor: FakeExtractor
        let importer: HighlightsImporter
        var stateURL: URL { tmp.appendingPathComponent("state.json") }
        func text(_ path: String) throws -> String { try String(contentsOf: folder.url(forRelativePath: path), encoding: .utf8) }
    }

    static func env() throws -> Env {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("foolscap-import-\(UUID().uuidString)")
        let folder = NotesFolder(root: tmp.appendingPathComponent("Notes"))
        try folder.ensureLayout()
        let library = try NotebookLibrary(folder: folder, indexPath: TestIndex.path)
        library.indexesHighlights = true
        let extractor = FakeExtractor()
        let importer = HighlightsImporter(extractor: extractor, library: library, stateURL: tmp.appendingPathComponent("state.json"))
        return Env(tmp: tmp, folder: folder, library: library, extractor: extractor, importer: importer)
    }

    @Test func firstRunWritesFilesCoversAndLedger() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        x.books = [Self.book("B1", "Moby Dick"), Self.book("B2", "Cloud Only", downloaded: false), Self.book("B3", "A PDF", format: .pdf),
                   Self.book("B4", "No highlights"), Self.book("B5", "Broken")]
        x.annotations = ["B1": [Self.annotation(200, note: "why"), Self.annotation(100)], "B2": [Self.annotation(1)],
                         "B3": [Self.annotation(1)], "B5": [Self.annotation(1), Self.annotation(2)]]
        x.texts = ["B1": [100: ["Call me Ishmael."], 200: ["Some years ago", "never mind how long."]]]
        x.covers = ["B1": Data([0xFF, 0xD8, 0xFF, 0])]
        x.failures = ["B5": .positionMismatch(book: 5, file: 6)]

        let report = try await env.importer.run { _ in }
        #expect(report.booksSeen == 4 && report.booksWritten == 1 && report.highlightsAdded == 2 && report.coversWritten == 1)
        // Unreadable books are noted up front; failures during reading come after, in title order.
        #expect(report.skipped.map(\.title) == ["A PDF", "Cloud Only", "Broken"])
        #expect(report.skipped.map(\.reason) == ["unsupported format (PDF)", "not downloaded in the Kindle app", "positions don't line up (app 5, file 6)"])
        #expect(x.preparedBooks == ["B5", "B1"])
        let text = try env.text("Highlights/Moby Dick.md")
        #expect(text == """
            # Moby Dick
            Author B1
            #kindle

            > Call me Ishmael.
            > — pos 100 · \(HighlightMarkdown.dateFormatter.string(from: Date(timeIntervalSince1970: 1_700_000_000)))

            > Some years ago
            > never mind how long.
            > *Note:* why
            > — pos 200 · \(HighlightMarkdown.dateFormatter.string(from: Date(timeIntervalSince1970: 1_700_000_000)))

            """)
        #expect(FileManager.default.fileExists(atPath: env.folder.url(forRelativePath: "Highlights/Moby Dick.jpg").path))
        #expect(try env.library.index.highlights().count == 2)
        #expect(try env.library.index.highlightBooks().map(\.title) == ["Moby Dick"])
        let state = HighlightsState.load(from: env.stateURL)
        #expect(state.books["B1"]?.path == "Highlights/Moby Dick.md" && state.books["B1"]?.coverDone == true)
        #expect(state.annotations.count == 2 && state.lastRun != nil)

        // A second run finds nothing to do; only the book that failed is tried again.
        x.extractCalls = []
        let again = try await env.importer.run { _ in }
        #expect(again.highlightsAdded == 0 && again.booksWritten == 0 && x.extractCalls == ["B5"])
        #expect(try env.text("Highlights/Moby Dick.md") == text)
    }

    @Test func newerKindleEditsReplaceInPlaceAndKeepTags() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        x.books = [Self.book("B1", "Moby Dick")]
        x.annotations = ["B1": [Self.annotation(100)]]
        x.texts = ["B1": [100: ["Call me Ishmael."]]]
        _ = try await env.importer.run { _ in }
        // The user tags and hearts it.
        let doc = await env.library.loadedDocument(atRelativePath: "Highlights/Moby Dick.md")
        try doc.replaceHighlightMeta(line: 4, expectedKey: HighlightItem.contentKey(for: ["Call me Ishmael."]),
                                     with: HighlightMeta(position: 100, tags: ["sea"], isFavourite: true))
        await env.library.save()
        // The Kindle extends the highlight (same annotation, newer modified time, new text) and adds one.
        x.annotations = ["B1": [Self.annotation(100, modified: 50), Self.annotation(300)]]
        x.texts = ["B1": [100: ["Call me Ishmael. Some years ago."], 300: ["Later."]]]
        let report = try await env.importer.run { _ in }
        #expect(report.highlightsUpdated == 1 && report.highlightsAdded == 1)
        let parsed = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "Highlights/Moby Dick.md")
        #expect(parsed.items.map(\.text) == ["Call me Ishmael. Some years ago.", "Later."])
        #expect(parsed.items[0].meta.tags == ["sea"] && parsed.items[0].isFavourite)
        // A highlight whose start moved (a new Kindle id over the same passage) replaces the old block, keeping its tags.
        x.annotations = ["B1": [Self.annotation(95), Self.annotation(300)]]
        x.texts = ["B1": [95: ["Ishmael, some years ago."], 300: ["Later."]]]
        let moved = try await env.importer.run { _ in }
        #expect(moved.highlightsUpdated == 1 && moved.highlightsAdded == 0)
        let p3 = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p")
        #expect(p3.items.map(\.text) == ["Ishmael, some years ago.", "Later."])
        #expect(p3.items[0].meta.tags == ["sea"] && p3.items[0].isFavourite && p3.items[0].meta.position == 95)
        // A highlight deleted on the Kindle leaves the file, tags and all.
        x.annotations = ["B1": [Self.annotation(300)]]
        let deleted = try await env.importer.run { _ in }
        #expect(deleted.highlightsRemoved == 1 && deleted.booksWritten == 1)
        let p4 = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p")
        #expect(p4.items.map(\.text) == ["Later."] && !p4.items[0].isHidden)
        let afterDeletion = try env.text("Highlights/Moby Dick.md")
        #expect(afterDeletion.components(separatedBy: "\n\n").count == 2 && afterDeletion.hasSuffix("\n") && !afterDeletion.hasSuffix("\n\n"))
        // Nothing further to do once it is gone.
        let quiet = try await env.importer.run { _ in }
        #expect(quiet.highlightsRemoved == 0 && quiet.booksWritten == 0)
        // A lost ledger does not duplicate what the file already holds.
        try? FileManager.default.removeItem(at: env.stateURL)
        let fresh = HighlightsImporter(extractor: x, library: env.library, stateURL: env.stateURL)
        let rebuilt = try await fresh.run { _ in }
        let rebuiltItems = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p").items
        #expect(rebuilt.booksWritten == 0 && rebuiltItems.map(\.text) == ["Later."])
    }

    /// Pieces of one passage merged on the Kindle (the first stretched over the
    /// rest, the others deleted) become one block: the first's, with the
    /// pieces' tags and ♥.
    @Test func piecesMergedOnTheKindleBecomeOneBlock() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        let path = "Highlights/Moby Dick.md"
        x.books = [Self.book("B1", "Moby Dick")]
        x.annotations = ["B1": [Self.annotation(100), Self.annotation(111), Self.annotation(122), Self.annotation(300)]]
        x.texts = ["B1": [100: ["Call me"], 111: ["Ishmael."], 122: ["Some years ago."], 300: ["Later."]]]
        _ = try await env.importer.run { _ in }
        // The reader tags the first two pieces and hearts the third.
        let doc = await env.library.loadedDocument(atRelativePath: path)
        for (text, change) in [("Call me", { (m: inout HighlightMeta) in m.tags = ["sea"] }),
                               ("Ishmael.", { (m: inout HighlightMeta) in m.tags = ["names", "sea"] }),
                               ("Some years ago.", { (m: inout HighlightMeta) in m.isFavourite = true })] {
            let item = try #require(HighlightParser.parse(doc.text, path: path).items.first { $0.text == text })
            try doc.replaceHighlightMeta(line: item.line, expectedKey: item.contentKey, change: change)
        }
        await env.library.save()
        // The merge: the first annotation now runs to the third's end, with a later modified time; the other two are gone.
        var merged = Self.annotation(100, modified: 50)
        merged.end = 132
        x.annotations = ["B1": [merged, Self.annotation(300)]]
        x.texts = ["B1": [100: ["Call me Ishmael. Some years ago."], 300: ["Later."]]]
        let report = try await env.importer.run { _ in }
        #expect(report.highlightsUpdated == 1 && report.highlightsRemoved == 2 && report.highlightsAdded == 0)
        let items = HighlightParser.parse(try env.text(path), path: path).items
        #expect(items.map(\.text) == ["Call me Ishmael. Some years ago.", "Later."])
        #expect(items[0].meta.tags == ["sea", "names"] && items[0].isFavourite && items[0].meta.position == 100)
        #expect(items[1].meta.tags.isEmpty && !items[1].isFavourite)
        // Settled: the next pass has nothing to do.
        let quiet = try await env.importer.run { _ in }
        #expect(quiet.highlightsUpdated == 0 && quiet.highlightsRemoved == 0 && quiet.booksWritten == 0)
    }

    /// Blocks an earlier version left hidden when the Kindle deleted them (their
    /// ledger entries dropped) are removed once; a block the reader hid stays.
    @Test func oldHiddenDeletionsArePrunedOnce() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        x.books = [Self.book("B1", "Moby Dick")]
        x.annotations = ["B1": [Self.annotation(100), Self.annotation(150), Self.annotation(200)]]
        x.texts = ["B1": [100: ["Call me Ishmael."], 150: ["Gone from the Kindle."], 200: ["Later."]]]
        _ = try await env.importer.run { _ in }
        // As the old importer left things: the reader hid the first; the Kindle deleted the
        // second, so its block was marked hidden and its ledger entry dropped.
        let doc = await env.library.loadedDocument(atRelativePath: "Highlights/Moby Dick.md")
        let keyOf = { (text: String) in HighlightItem.contentKey(for: [text]) }
        try doc.replaceHighlightMeta(line: 4, expectedKey: keyOf("Call me Ishmael.")) { $0.tags = ["sea"]; $0.isHidden = true }
        try doc.replaceHighlightMeta(line: 7, expectedKey: keyOf("Gone from the Kindle.")) { $0.isHidden = true }
        await env.library.save()
        var state = HighlightsState.load(from: env.stateURL)
        state.annotations["B1/kindle.highlight-150"] = nil
        state.books["B1"]?.hiddenPruned = nil
        try state.save(to: env.stateURL)
        x.annotations = ["B1": [Self.annotation(100), Self.annotation(200)]]
        let upgraded = HighlightsImporter(extractor: x, library: env.library, stateURL: env.stateURL)
        let pruned = try await upgraded.run { _ in }
        #expect(pruned.highlightsRemoved == 1 && pruned.booksWritten == 1)
        let p = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p")
        #expect(p.items.map(\.text) == ["Call me Ishmael.", "Later."] && p.items[0].isHidden && p.items[0].meta.tags == ["sea"])
        #expect(HighlightsState.load(from: env.stateURL).books["B1"]?.hiddenPruned == true)
        let again = try await upgraded.run { _ in }
        #expect(again.highlightsRemoved == 0 && again.booksWritten == 0)
    }

    /// New blocks carry the location once the Kindle has sized the book; blocks from
    /// before are given theirs once, and a book without a scale waits for one.
    @Test func locationsAreWrittenAndBackfilledOnce() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        x.books = [Self.book("B1", "Moby Dick")]
        x.annotations = ["B1": [Self.annotation(300)]]
        x.texts = ["B1": [300: ["Call me Ishmael."], 600: ["Later."]]]
        _ = try await env.importer.run { _ in }
        #expect(HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p").items.map(\.meta.location) == [nil])
        let unsized = try await env.importer.run { _ in }
        #expect(unsized.booksWritten == 0)
        // The Kindle now reports the scale: the old block is filled in, nothing else changes.
        x.books = [Self.book("B1", "Moby Dick", maxPosition: 488453, maxLocation: 3257)]
        let sized = try await env.importer.run { _ in }
        #expect(sized.booksWritten == 1 && sized.highlightsAdded == 0)
        let filled = HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p").items
        #expect(filled.map(\.meta.location) == [3] && filled.map(\.meta.position) == [300])
        let state = HighlightsState.load(from: env.stateURL)
        #expect(state.books["B1"]?.locationsFilled == true && state.books["B1"]?.maxLocation == 3257)
        // A new highlight arrives with its location.
        x.annotations = ["B1": [Self.annotation(300), Self.annotation(600)]]
        _ = try await env.importer.run { _ in }
        #expect(HighlightParser.parse(try env.text("Highlights/Moby Dick.md"), path: "p").items.map(\.meta.location) == [3, 5])
        let quiet = try await env.importer.run { _ in }
        #expect(quiet.booksWritten == 0)
    }

    @Test func titleCollisionsEmptiesAndAccessErrors() async throws {
        let env = try Self.env()
        defer { try? FileManager.default.removeItem(at: env.tmp) }
        let x = env.extractor
        x.books = [Self.book("B1", "Same: Title"), Self.book("B2", "Same: Title")]
        x.annotations = ["B1": [Self.annotation(1), Self.annotation(2)], "B2": [Self.annotation(1)]]
        x.texts = ["B1": [1: ["One"]], "B2": [1: ["Two"]]]
        let report = try await env.importer.run { _ in }
        #expect(report.empties == 1)
        let state = HighlightsState.load(from: env.stateURL)
        #expect(Set(state.books.values.map(\.path)) == ["Highlights/Same_ Title.md", "Highlights/Same_ Title (2).md"])
        #expect(state.annotations["B1/kindle.highlight-2"]?.empty == true)
        x.extractCalls = []
        _ = try await env.importer.run { _ in }
        #expect(x.extractCalls.isEmpty)   // the empty range is not retried

        x.listingError = .accessDenied("blocked")
        await #expect(throws: ExtractionFailure.accessDenied("blocked")) { try await env.importer.run { _ in } }
    }
}

@Suite struct DailyPicksTests {
    static func items(_ n: Int, favourites: Set<Int> = [], hidden: Set<Int> = []) -> [HighlightItem] {
        (0..<n).map { i in
            HighlightItem(path: "Highlights/b\(i % 5).md", line: i, metaLine: i + 1, bookTitle: "B", bookAuthor: "",
                          paragraphs: ["Quote \(i)"], note: nil,
                          meta: HighlightMeta(position: i, isFavourite: favourites.contains(i), isHidden: hidden.contains(i)))
        }
    }

    @Test func sameDaySamePicksDifferentDaysDiffer() {
        let items = Self.items(200, hidden: [3, 4])
        var h1 = DailyPickHistory(), h2 = DailyPickHistory()
        let a = DailyPicks.picks(items, day: "2026-09-26", history: &h1)
        let b = DailyPicks.picks(items, day: "2026-09-26", history: &h2)
        #expect(a.count == 3 && a == b)
        #expect(Set(a.map(\.contentKey)).count == 3)
        #expect(Set(a.map(\.path)).count == 3)   // three different books when there are enough
        #expect(h1.days["2026-09-26"] == a.map(\.contentKey))
        let c = DailyPicks.picks(items, day: "2026-09-27", history: &h1)
        #expect(c != a)
        #expect(!a.contains { $0.isHidden } && !c.contains { $0.isHidden })
        // Fewer eligible items than picks.
        var h3 = DailyPickHistory()
        #expect(DailyPicks.picks(Self.items(2), day: "2026-09-26", history: &h3).count == 2)
        #expect(DailyPicks.picks([], day: "2026-09-26", history: &h3).isEmpty)
    }

    @Test func favouritesComeUpMoreAndRecentOnesLess() {
        let items = Self.items(100, favourites: Set(0..<10))
        var favouriteHits = 0
        for day in 0..<500 {
            var h = DailyPickHistory()
            let picks = DailyPicks.picks(items, day: String(format: "2026-%02d-%02d", day % 12 + 1, day % 28 + 1) + "-\(day)", history: &h)
            favouriteHits += picks.filter(\.isFavourite).count
        }
        // 10% of items carry 3× weight: about a quarter of picks, well above the 10% of an unweighted draw.
        #expect(favouriteHits > 500 * 3 / 6 && favouriteHits < 500 * 3 / 2)

        let plain = Self.items(100)
        let shown = Set(plain.prefix(50).map(\.contentKey))
        var count = 0
        for day in 0..<300 {
            let ranked = DailyPicks.ranked(plain, day: "d\(day)", recent: shown)
            count += ranked.prefix(3).filter { shown.contains($0.contentKey) }.count
        }
        // Half the items are recent at a quarter of the weight: about a fifth of the picks, never none.
        #expect(count > 900 / 12 && count < 900 / 3)
    }

    @Test func pinnedPicksSurviveAndHidingPromotesTheNext() {
        let items = Self.items(50)
        var history = DailyPickHistory()
        let first = DailyPicks.picks(items, day: "2026-09-26", history: &history)
        // More items arrive; the day's picks stay.
        let more = items + Self.items(80).map { var i = $0; i.path = "Highlights/other.md"; i.line += 1000; i.paragraphs = ["Other \(i.line)"]; return i }
            .map { HighlightItem(path: $0.path, line: $0.line, metaLine: $0.line + 1, bookTitle: "B", bookAuthor: "", paragraphs: $0.paragraphs, note: nil, meta: $0.meta) }
        #expect(DailyPicks.picks(more, day: "2026-09-26", history: &history) == first)
        // Hiding one replaces just that slot.
        var hidden = more
        if let i = hidden.firstIndex(where: { $0.id == first[1].id }) { hidden[i].meta.isHidden = true }
        let after = DailyPicks.picks(hidden, day: "2026-09-26", history: &history)
        #expect(after.count == 3 && after[0] == first[0] && after[1] == first[2] && !first.contains(after[2]))
        #expect(history.days["2026-09-26"] == after.map(\.contentKey))
        // Recent keys come from earlier days within the window only.
        history.days["2026-09-01"] = ["old"]; history.days["2026-06-01"] = ["ancient"]
        #expect(DailyPicks.recentKeys(history, before: "2026-09-26") == ["old"])
        history.prune(keeping: 30)
        #expect(history.days.keys.sorted() == ["2026-09-01", "2026-09-26"])
        // Timed draws are keyed by their stamp and prune by the day they begin with.
        history.days["2026-09-26 09:15:00"] = ["morning"]; history.days["2026-08-20 22:00:00"] = ["stale"]
        #expect(DailyPicks.recentKeys(history, before: "2026-09-26 21:00:00") == Set(["old", "morning"] + after.map(\.contentKey)))
        history.prune(keeping: 30)
        #expect(history.days.keys.sorted() == ["2026-09-01", "2026-09-26", "2026-09-26 09:15:00"])
    }

    @Test func drawKeysFollowTheRefreshCadence() {
        let opened = DailyPicks.stampFormatter.date(from: "2026-09-26 08:00:00")!
        let now = opened.addingTimeInterval(3600)
        var h = DailyPickHistory()
        // Midnight cadence: the day, whatever was drawn before.
        #expect(DailyPicks.drawKey(for: .daily, history: h, now: now, openedAt: opened) == "2026-09-26")
        // Nothing drawn yet: a timed cadence stamps the moment.
        #expect(DailyPicks.drawKey(for: .every24Hours, history: h, now: now, openedAt: opened) == "2026-09-26 09:00:00")
        h.drawKey = "2026-09-26 09:00:00"; h.drawnAt = now
        // Still fresh 23 hours on, stale at 24; 12 hours runs out sooner.
        #expect(DailyPicks.drawKey(for: .every24Hours, history: h, now: now.addingTimeInterval(23 * 3600), openedAt: opened) == "2026-09-26 09:00:00")
        // Stamped in local time: 24 real hours on can read 10:00 across a daylight-saving change.
        #expect(DailyPicks.drawKey(for: .every24Hours, history: h, now: now.addingTimeInterval(24 * 3600), openedAt: opened) == DailyPicks.stampKey(now.addingTimeInterval(24 * 3600)))
        #expect(DailyPicks.drawKey(for: .every12Hours, history: h, now: now.addingTimeInterval(13 * 3600), openedAt: opened) == "2026-09-26 22:00:00")
        #expect(DailyPicks.nextRefresh(for: .every24Hours, history: h, now: now) == now.addingTimeInterval(24 * 3600))
        #expect(DailyPicks.nextRefresh(for: .eachOpen, history: h, now: now) == nil)
        // Each open: a draw from this run stays; one from an earlier run is replaced.
        #expect(DailyPicks.drawKey(for: .eachOpen, history: h, now: now.addingTimeInterval(7200), openedAt: opened) == "2026-09-26 09:00:00")
        #expect(DailyPicks.drawKey(for: .eachOpen, history: h, now: now.addingTimeInterval(7200), openedAt: now.addingTimeInterval(60)) == "2026-09-26 11:00:00")
        // A plain day key from the midnight cadence carries over until its time runs out.
        h.drawKey = "2026-09-26"; h.drawnAt = opened
        #expect(DailyPicks.drawKey(for: .every24Hours, history: h, now: now, openedAt: opened) == "2026-09-26")
    }
}
