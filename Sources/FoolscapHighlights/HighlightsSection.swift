import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// Import progress and outcome, for the page and the settings pane.
@MainActor
@Observable
public final class HighlightsImportStatus {
    public var isRunning = false
    public var phase: String?
    public var lastRun: Date?
    public var lastReport: ImportReport?
    public var lastError: String?
    /// The Kindle app's container could not be read: Full Disk Access.
    public var needsFullDiskAccess = false
    public init() {}
}

/// When the Kindle app's annotations are checked for new highlights. Every
/// choice but `manual` also checks once when the tab starts.
public enum HighlightsImportSchedule: String, CaseIterable, Sendable {
    case atLaunch, whenKindleSyncs, hourly, everyThreeHours, daily, manual

    public static let key = "highlightsImportSchedule"
    /// Whether an import may open the Kindle app hidden to fetch what is new (default on).
    public static let opensKindleKey = "highlightsOpensKindle"

    public var title: String {
        switch self {
        case .atLaunch: return "When Foolscap opens"
        case .whenKindleSyncs: return "Whenever the Kindle app syncs"
        case .hourly: return "Every hour"
        case .everyThreeHours: return "Every 3 hours"
        case .daily: return "Once a day"
        case .manual: return "Only when I ask"
        }
    }

    var minutes: Int? {
        switch self {
        case .hourly: return 60
        case .everyThreeHours: return 180
        case .daily: return 24 * 60
        default: return nil
        }
    }

    /// Whether the tab's start should import: every schedule but manual does,
    /// and "once a day" only when the last run is a day old.
    public static func startupImportDue(_ schedule: HighlightsImportSchedule, lastRun: Date?, now: Date = Date()) -> Bool {
        switch schedule {
        case .manual: return false
        case .daily: return lastRun.map { now.timeIntervalSince($0) >= 24 * 3600 } ?? true
        default: return true
        }
    }
}

/// The Highlights tab: Kindle highlights as one markdown file per book, three
/// of them a day, browsed by cover, searched and tagged like tasks.
@MainActor
@Observable
public final class HighlightsSection: NotebookSection {
    public static let sectionID = "highlights"
    public let id = HighlightsSection.sectionID
    public let tab = TabAppearance(label: "Highlights", systemImage: "highlighter", colorIndex: 2, shortcut: "l")

    public enum Mode: Equatable {
        case today, books
        case book(String)
    }

    /// The shelf first: the day's three are on the flyleaf already.
    public var mode: Mode = .books
    public var searchText = "" {
        didSet { if searchText != oldValue { scheduleSearch() } }
    }
    /// Highlights matching the search field, across every book: found off the main
    /// actor a moment after typing stops, and capped, so a short query cannot stall
    /// the page by building thousands of rows.
    public private(set) var searchResults: [HighlightItem] = []
    /// How many matched in all, when more than `searchResultLimit` did.
    public private(set) var searchResultTotal = 0
    public static let searchResultLimit = 150
    /// Books whose title or author carry every word of the search (and, with a
    /// `#tag`, holding a highlight so tagged): shown as a shelf above the quotes.
    public private(set) var searchBooks: [SearchIndex.HighlightBookRecord] = []
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    public var selectedTag: String?
    /// Every highlight in the index, in reading order per book.
    public private(set) var items: [HighlightItem] = []
    public private(set) var books: [SearchIndex.HighlightBookRecord] = []
    /// Book path → its cover file, found once per reload (not stat-ed per cell).
    public private(set) var coverURLs: [String: URL] = [:]
    /// Book path → the Kindle's id for it, from the importer's ledger: what a
    /// `kindle://` link names. Books this Mac never imported have none.
    public private(set) var kindleBookIDs: [String: String] = [:]
    /// Today's three.
    public private(set) var picks: [HighlightItem] = []
    /// A highlight to scroll to once its book page is shown (from search or a card).
    public var pendingHighlightID: String?
    /// Turns the notebook to this tab; false when it is already the open one. Set by the app.
    @ObservationIgnored public var turnToTab: (() -> Bool)?
    public let status = HighlightsImportStatus()
    let library: NotebookLibrary

    @ObservationIgnored private let extractor: any KindleExtracting
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private let dailyURL: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var importer: HighlightsImporter?
    @ObservationIgnored private var scheduler: PeriodicScheduler?
    @ObservationIgnored private var watcher: KindleWatcher?
    @ObservationIgnored private var changeListener: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var picksTask: Task<Void, Never>?
    /// When this run of the app began, for "each time Foolscap opens".
    @ObservationIgnored private let openedAt = Date()
    @ObservationIgnored private var history = DailyPickHistory()
    /// Edits are written one after another (see `edit`).
    @ObservationIgnored private var writeChain: Task<Void, Never>?
    @ObservationIgnored private lazy var provider = HighlightsSearchProvider(section: self)
    @ObservationIgnored private var started = false

    /// What reads the Kindle: the app's files on the Mac; nothing on the phone, which
    /// only reads the highlight files the Mac writes.
    public static var defaultExtractor: any KindleExtracting {
        #if canImport(AppKit)
        NativeKindleExtractor()
        #else
        NoKindleExtractor()
        #endif
    }

    /// Whether this device imports from the Kindle app at all.
    public static var imports: Bool {
        #if canImport(AppKit)
        true
        #else
        false
        #endif
    }

    public init(library: NotebookLibrary, extractor: any KindleExtracting = HighlightsSection.defaultExtractor,
                stateURL: URL = HighlightsPaths.stateURL, dailyURL: URL = HighlightsPaths.dailyURL,
                defaults: UserDefaults = .standard) {
        self.library = library
        self.extractor = extractor
        self.stateURL = stateURL
        self.dailyURL = dailyURL
        self.defaults = defaults
    }

    // MARK: Settings

    public var schedule: HighlightsImportSchedule {
        HighlightsImportSchedule(rawValue: defaults.string(forKey: HighlightsImportSchedule.key) ?? "") ?? .atLaunch
    }

    /// Called by the settings pane after the schedule changes.
    public func settingsChanged() {
        guard started else { return }
        applySchedule()
    }

    public var picksRefresh: HighlightsPicksRefresh {
        HighlightsPicksRefresh(rawValue: defaults.string(forKey: HighlightsPicksRefresh.key) ?? "") ?? .daily
    }

    /// Called by the settings pane after the picks cadence changes: the current
    /// draw stays up if it is still fresh under the new rule.
    public func picksRefreshChanged() {
        guard started else { return }
        refreshPicks()
        schedulePicksRefresh()
    }

    #if canImport(AppKit)
    public var kindleInstalled: Bool {
        KindleLibrary.isInstalled(dataDirectory: (extractor as? NativeKindleExtractor)?.dataDirectory ?? KindleLibrary.defaultDataDirectory)
    }
    public var kfxAvailability: KFXExtractor.Availability { (extractor as? NativeKindleExtractor)?.kfx.availability ?? .ready }
    #else
    public var kindleInstalled: Bool { false }
    #endif

    // MARK: Lifecycle

    /// Load the index, watch for changes and start the import schedule. Off
    /// (the tab disabled), none of this exists.
    public func start() {
        guard !started else { return }
        started = true
        history = DailyPickHistory.load(from: dailyURL)
        // The phone never imports: no importer, no schedule, no startup pass.
        if Self.imports { importer = HighlightsImporter(extractor: extractor, library: library, stateURL: stateURL) }
        changeListener = Task { [weak self] in
            guard let self else { return }
            for await _ in library.changes {
                guard !Task.isCancelled else { return }
                self.scheduleReload()
            }
        }
        scheduleReload()
        applySchedule()
        let state = HighlightsState.load(from: stateURL)
        kindleBookIDs = Self.bookIDs(in: state)
        if Self.imports, HighlightsImportSchedule.startupImportDue(schedule, lastRun: state.lastRun) {
            startupTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.importNow()
            }
        }
        schedulePicksRefresh()
    }

    public func stop() {
        started = false
        scheduler?.stop(); scheduler = nil
        watcher?.stop(); watcher = nil
        changeListener?.cancel(); changeListener = nil
        reloadTask?.cancel(); reloadTask = nil
        startupTask?.cancel(); startupTask = nil
        picksTask?.cancel(); picksTask = nil
        cancelImport()
        importer = nil
    }

    private func applySchedule() {
        scheduler?.stop(); scheduler = nil
        watcher?.stop(); watcher = nil
        guard Self.imports else { return }
        let schedule = self.schedule
        #if canImport(AppKit)
        if let minutes = schedule.minutes {
            let s = PeriodicScheduler(identifier: "com.seanmatheny.foolscap.highlights-import") { [weak self] in self?.importNow() }
            s.start(minutes: minutes)
            scheduler = s
        } else if schedule == .whenKindleSyncs,
                  let url = KindleAnnotations.databaseURL(dataDirectory: (extractor as? NativeKindleExtractor)?.dataDirectory ?? KindleLibrary.defaultDataDirectory) {
            let w = KindleWatcher(url: url) { [weak self] in self?.importNow(opensKindle: false) }
            w.start()
            watcher = w
        }
        #endif
    }

    /// Re-draw the picks when they fall due: at local midnight, or when the
    /// timed cadence runs out. Each draw sets the next wait.
    private func schedulePicksRefresh() {
        picksTask?.cancel()
        picksTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                guard let next = DailyPicks.nextRefresh(for: picksRefresh, history: history, now: now) else { return }
                try? await Task.sleep(for: .seconds(max(60, next.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                self.refreshPicks()
            }
        }
    }

    // MARK: Import

    public var opensKindle: Bool {
        defaults.object(forKey: HighlightsImportSchedule.opensKindleKey) == nil ? true : defaults.bool(forKey: HighlightsImportSchedule.opensKindleKey)
    }

    /// Import now. Kindle only fetches new highlights while it runs, so unless
    /// told otherwise this first opens it hidden, waits for its sync, and quits
    /// it again afterwards (never a Kindle the user had open).
    public func importNow(opensKindle: Bool = true) {
        guard Self.imports, importTask == nil, let importer else { return }
        let status = self.status
        status.isRunning = true
        status.lastError = nil
        #if canImport(AppKit)
        let dataDirectory = (extractor as? NativeKindleExtractor)?.dataDirectory
        let launchesKindle = opensKindle && self.opensKindle && dataDirectory == KindleLibrary.defaultDataDirectory
            && KindleApp.isInstalled && KindleApp.running == nil
        #else
        let launchesKindle = false
        #endif
        importTask = Task { [weak self] in
            #if canImport(AppKit)
            var launched: NSRunningApplication?
            defer { if let launched { KindleApp.quit(launched) } }
            #endif
            do {
                #if canImport(AppKit)
                if launchesKindle {
                    status.phase = "Opening Kindle to fetch new highlights…"
                    launched = try await KindleApp.launchHidden()
                    status.phase = "Waiting for Kindle to sync…"
                    _ = await KindleApp.waitForSync(of: KindleApp.syncFiles(dataDirectory: KindleLibrary.defaultDataDirectory), timeout: 45)
                    try Task.checkCancellation()
                }
                #else
                _ = launchesKindle
                #endif
                let report = try await importer.run { phase in
                    Task { @MainActor in status.phase = phase }
                }
                status.lastReport = report
                status.lastRun = Date()
                status.needsFullDiskAccess = false
                let ledger = await importer.state
                self?.kindleBookIDs = Self.bookIDs(in: ledger)
            } catch is CancellationError {
            } catch let failure as ExtractionFailure {
                status.lastError = failure.message
                if case .accessDenied = failure { status.needsFullDiskAccess = true }
            } catch {
                status.lastError = error.localizedDescription
            }
            status.isRunning = false
            status.phase = nil
            self?.importTask = nil
        }
    }

    public func cancelImport() {
        importTask?.cancel()
        importTask = nil
        status.isRunning = false
        status.phase = nil
    }

    // MARK: Data

    /// Coalesce bursts of change notifications.
    /// Every save anywhere in the notebook lands here: the table is re-read only when
    /// a book file's indexed hash changed (`notesStamp`), not for a keystroke in a
    /// daily note.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            let index = self.library.index
            let stamp = await Task.detached(priority: .utility) { try? index.notesStamp(under: "Highlights/") }.value
            guard !Task.isCancelled, stamp == nil || stamp != self.loadedStamp else { return }
            await self.reload()
        }
    }

    /// The `notesStamp` of `Highlights/` the last reload read.
    @ObservationIgnored private var loadedStamp: String?

    public func reload() async {
        let index = library.index
        let (items, books, stamp) = await Task.detached(priority: .userInitiated) {
            ((try? index.highlights()) ?? [], (try? index.highlightBooks()) ?? [], try? index.notesStamp(under: "Highlights/"))
        }.value
        loadedStamp = stamp
        // Assigning an equal value still notifies observers and re-renders the page.
        if items != self.items {
            self.items = items
            refreshSearch()
        }
        var seen = Set<String>()
        let shelf = books.filter { seen.insert($0.path).inserted }
        // Every save in the notebook lands here: the covers are stat-ed and warmed only
        // when the shelf changed, or for books still without one (the importer can
        // write a cover on a pass that adds no highlight).
        let shelfChanged = shelf != self.books
        if shelfChanged { self.books = shelf }
        let folder = library.folder
        let known = coverURLs
        let paths = shelf.map(\.path).filter { shelfChanged || known[$0] == nil }
        if !paths.isEmpty {
            let found = await Task.detached(priority: .userInitiated) {
                var found: [String: URL] = [:]
                for path in paths {
                    let url = folder.url(forRelativePath: HighlightsImporter.coverPath(for: path))
                    if FileManager.default.fileExists(atPath: url.path) { found[path] = url }
                }
                return found
            }.value
            coverURLs = shelfChanged ? found : known.merging(found) { _, new in new }
            CoverCache.shared.warm(Array(found.values), maxPixels: CoverThumbnail.shelfPixels)
        }
        refreshPicks()
    }

    private func refreshPicks() {
        let now = Date()
        let key = DailyPicks.drawKey(for: picksRefresh, history: history, now: now, openedAt: openedAt)
        var h = history
        let picks = DailyPicks.picks(items, day: key, history: &h)
        if h.drawKey != key { h.drawKey = key; h.drawnAt = now }
        if h != history {
            h.prune()
            history = h
            try? h.save(to: dailyURL)
        }
        if picks != self.picks { self.picks = picks }
    }

    public var knownTags: [String] { library.knownTags }

    public func highlights(inBook path: String) -> [HighlightItem] { items.filter { $0.path == path } }

    public func book(at path: String) -> SearchIndex.HighlightBookRecord? { books.first { $0.path == path } }

    /// The cover beside the book file, when there is one.
    public func coverURL(for path: String) -> URL? { coverURLs[path] }

    nonisolated private static func bookIDs(in state: HighlightsState) -> [String: String] {
        Dictionary(state.books.map { ($0.value.path, $0.key) }, uniquingKeysWith: { a, _ in a })
    }

    /// A link that opens the book in the Kindle app at the highlight, when the
    /// highlight has a location and the ledger knows the book.
    public func kindleURL(for item: HighlightItem) -> URL? {
        guard let id = kindleBookIDs[item.path], let location = item.meta.location,
              var parts = URLComponents(string: "kindle://book") else { return nil }
        parts.queryItems = [URLQueryItem(name: "action", value: "open"), URLQueryItem(name: "asin", value: id),
                            URLQueryItem(name: "location", value: String(location))]
        return parts.url
    }

    /// The tags in use across highlights, most used first.
    public var highlightTags: [String] {
        var counts: [String: Int] = [:]
        for item in items { for tag in item.tags { counts[tag, default: 0] += 1 } }
        return counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
    }

    public var searchQuery: SearchQuery { SearchQuery(searchText) }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchQuery
        // A lone `#` only wants suggestions; one letter would match nearly everything.
        guard !query.isEmpty, query.wordText.count >= 2 || query.hasTagFilter else {
            searchResults = []; searchResultTotal = 0; searchBooks = []
            return
        }
        let pool = items
        let shelf = books
        let limit = Self.searchResultLimit
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let (hits, total, found) = await Task.detached(priority: .userInitiated) { () -> ([HighlightItem], Int, [SearchIndex.HighlightBookRecord]) in
                var hits: [HighlightItem] = []
                var total = 0
                for item in pool where Self.matches(item, query) {
                    total += 1
                    if hits.count < limit { hits.append(item) }
                    if total % 200 == 0, Task.isCancelled { break }
                }
                let found = Self.matchingBooks(shelf, in: pool, query)
                return (hits, total, found)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.searchResults = hits
            self.searchResultTotal = total
            self.searchBooks = found
        }
    }

    /// Rerun after a reload, so results follow edits (a tag added, a highlight hidden).
    func refreshSearch() { scheduleSearch() }

    /// Wait for the search typed so far to land (tests).
    public func settleSearch() async { await searchTask?.value }

    /// A quote matches when every word is in it, its note, or its book's title and
    /// author, and at least one word is in the quote or note itself: a search that
    /// only names the book lists the book (`matchingBooks`), not its every quote.
    nonisolated static func matches(_ item: HighlightItem, _ query: SearchQuery) -> Bool {
        let words = query.words.map { $0.lowercased() }
        if !words.isEmpty {
            let own = (item.text + "\n" + (item.note ?? "")).lowercased()
            let hay = own + "\n" + (item.bookTitle + "\n" + item.bookAuthor).lowercased()
            guard words.allSatisfy({ hay.contains($0) }), words.contains(where: { own.contains($0) }) else { return false }
        }
        return tagsMatch(item.tags, query)
    }

    /// The books named by the search: every word in the title or author, and, with
    /// a `#tag` filter, at least one highlight in the book carrying the tags.
    nonisolated static func matchingBooks(_ books: [SearchIndex.HighlightBookRecord], in items: [HighlightItem], _ query: SearchQuery)
        -> [SearchIndex.HighlightBookRecord] {
        let words = query.words.map { $0.lowercased() }
        guard !words.isEmpty else { return [] }
        return books.filter { book in
            let hay = (book.title + "\n" + book.author).lowercased()
            guard words.allSatisfy({ hay.contains($0) }) else { return false }
            guard query.hasTagFilter else { return true }
            return items.contains { $0.path == book.path && tagsMatch($0.tags, query) }
        }
    }

    nonisolated private static func tagsMatch(_ tags: [String], _ query: SearchQuery) -> Bool {
        guard query.tags.allSatisfy({ tags.contains($0) }) else { return false }
        if let partial = query.pendingTag, !partial.isEmpty { return tags.contains { $0.hasPrefix(partial) } }
        return true
    }

    // MARK: Navigation

    public func open(book path: String, highlight id: String? = nil) {
        searchText = ""
        mode = .book(path)
        selectedTag = nil
        pendingHighlightID = id
    }

    public func showBooks() { mode = .books; selectedTag = nil }
    public func showToday() { mode = .today }

    // MARK: Edits (through the file, like tasks)

    public func toggleFavourite(_ item: HighlightItem) { edit(item) { $0.isFavourite.toggle() } }

    public func setHidden(_ item: HighlightItem, _ hidden: Bool) { edit(item) { $0.isHidden = hidden } }

    public func addTag(_ tag: String, to item: HighlightItem) {
        let clean = tag.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#")).lowercased()
        guard !clean.isEmpty else { return }
        edit(item) { if !$0.tags.contains(clean) { $0.tags.append(clean) } }
    }

    public func removeTag(_ tag: String, from item: HighlightItem) { edit(item) { $0.tags.removeAll { $0 == tag } } }

    /// Apply a change to the highlight's meta: the lists now (from the latest
    /// copy, since the caller's may predate an edit still being written), the
    /// file next, one write after another so each builds on the last.
    private func edit(_ item: HighlightItem, _ change: @escaping @Sendable (inout HighlightMeta) -> Void) {
        let current = items.first { $0.id == item.id } ?? item
        var meta = current.meta
        change(&meta)
        guard meta != current.meta else { return }
        if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].meta = meta }
        if let i = picks.firstIndex(where: { $0.id == item.id }) {
            if meta.isHidden { picks.remove(at: i) } else { picks[i].meta = meta }
        }
        let previous = writeChain
        writeChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let doc = await library.loadedDocument(atRelativePath: current.path)
            do {
                try doc.replaceHighlightMeta(line: current.line, expectedKey: current.contentKey, change: change)
                await library.save()
            } catch {
                status.lastError = "Could not edit the highlight: \(error)"
                await reload()
            }
        }
    }

    // MARK: NotebookSection

    public func makeRootView() -> AnyView { AnyView(HighlightsPage(section: self)) }

    /// The day's three, for the flyleaf shown when the app opens.
    public func makeFlyleafView() -> AnyView { AnyView(FlyleafView(section: self)) }

    public var searchProvider: (any SearchProvider)? { provider }

    public func makeSettingsPane() -> AnyView? { AnyView(HighlightsSettingsPane(section: self)) }

    /// A search hit: the book file and the highlight's first line.
    public func navigate(to route: SectionRoute) {
        searchText = ""
        open(book: route.path, highlight: route.line.map { HighlightItem.id(path: route.path, line: $0) })
    }
}

/// Watches the Kindle app's annotation database, so a sync on the Kindle
/// side triggers an import without any polling.
@MainActor
final class KindleWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var debounce: Task<Void, Never>?
    private var reopen: Task<Void, Never>?

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
    }

    func start() {
        // Only the source: a reopen after the database was replaced must not cancel the
        // import its replacement already asked for (it did, so that change was never read).
        closeSource()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { scheduleReopen(); return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename], queue: .main)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            let events = s.data
            if events.contains(.delete) || events.contains(.rename) {
                self.closeSource()
                self.scheduleReopen()
            }
            self.changed()
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    func stop() {
        closeSource()
        debounce?.cancel(); debounce = nil
        reopen?.cancel(); reopen = nil
    }

    private func closeSource() {
        source?.cancel()
        source = nil
    }

    /// The Kindle app writes in bursts while it syncs: wait for quiet.
    private func changed() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.onChange()
        }
    }

    private func scheduleReopen() {
        reopen?.cancel()
        reopen = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }
}
