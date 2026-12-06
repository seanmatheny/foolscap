import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// One note on the Reference shelf: `Reference/<Title>.md`, or the same in a folder.
public struct ReferenceNote: Identifiable, Hashable, Sendable {
    /// Relative to the notes folder: "Reference/Cooking/Recipes.md".
    public var path: String
    /// Relative to `Reference/`, the sidecar's key: "Cooking/Recipes.md".
    public var key: String
    /// The file name without ".md".
    public var title: String
    public var modified: Date
    public var size: Int
    /// iCloud has not downloaded it yet (the phone).
    public var isPlaceholder: Bool
    public var id: String { path }
    /// The folder it is filed in, relative to `Reference/`; "" on the top shelf.
    public var folder: String { ReferenceFolder.parent(of: key) }
    /// Its file's name: "Recipes.md".
    public var fileName: String { ReferenceFolder.name(of: key) }

    public static func key(forPath path: String) -> String {
        String(path.dropFirst(NotesFolder.referenceDirectoryName.count + 1))
    }

    public static func title(forKey key: String) -> String {
        let name = ReferenceFolder.name(of: key)
        return name.hasSuffix(".md") ? String(name.dropLast(3)) : name
    }
}

/// A folder on the Reference shelf: a directory under `Reference/`, three deep at most.
public struct ReferenceFolder: Identifiable, Hashable, Sendable {
    /// Relative to `Reference/`: "Cooking/Baking".
    public var key: String
    public var id: String { key }
    public var name: String { Self.name(of: key) }
    /// The folder it is in; "" for one on the top shelf.
    public var parent: String { Self.parent(of: key) }
    /// 1 on the top shelf, up to `NotesFolder.referenceFolderDepth`.
    public var depth: Int { Self.depth(of: key) }
    /// Relative to the notes folder: "Reference/Cooking/Baking".
    public var path: String { NotesFolder.referenceDirectoryName + "/" + key }

    public init(key: String) { self.key = key }

    public static func name(of key: String) -> String { key.split(separator: "/").last.map(String.init) ?? key }
    public static func parent(of key: String) -> String { key.lastIndex(of: "/").map { String(key[..<$0]) } ?? "" }
    public static func depth(of key: String) -> Int { key.isEmpty ? 0 : key.split(separator: "/").count }
    public static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    /// Whether `key` is `folder` or lies somewhere inside it (everything lies inside "").
    public static func contains(_ folder: String, _ key: String) -> Bool {
        folder.isEmpty || key == folder || key.hasPrefix(folder + "/")
    }
    /// "Cooking › Baking", for a menu or a caption.
    public static func trail(_ key: String) -> String { key.replacingOccurrences(of: "/", with: " › ") }
}

/// How the shelf is ordered.
public enum ReferenceSort: String, CaseIterable, Sendable {
    case title, edited
    public static let key = "referenceSort"
    public var label: String { self == .title ? "A–Z" : "Recent" }
}

public enum ReferenceError: LocalizedError, Equatable {
    case emptyTitle
    case exists(String)
    case emptyFolderName
    case folderExists(String)
    case tooDeep
    case intoItself
    case notDownloaded(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTitle: return "A note needs a title."
        case .exists(let title): return "There is already a note called “\(title)” there."
        case .emptyFolderName: return "A folder needs a name."
        case .folderExists(let name): return "There is already a folder called “\(name)” there."
        case .tooDeep: return "Folders go \(NotesFolder.referenceFolderDepth) deep at most."
        case .intoItself: return "A folder cannot go inside itself."
        case .notDownloaded(let title): return "“\(title)” is still in iCloud. Open it once so it downloads, then file it."
        }
    }
}

/// The Reference tab: long-running notes on a shelf of cloth-bound covers, each
/// opened in the editor. The covers' look comes from each note's title, overlaid
/// with what the reader chose in `Reference/.foolscap-covers.json`.
@MainActor
@Observable
public final class ReferenceSection: NotebookSection {
    public static let sectionID = "reference"
    public static let enabledKey = "referenceEnabled"
    public let id = ReferenceSection.sectionID
    public let tab = TabAppearance(label: "Reference", systemImage: "books.vertical", colorIndex: 6, shortcut: "r")

    /// On unless switched off: the tab needs no account, permission or helper.
    public static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    public enum Mode: Equatable {
        case shelf
        case note(String)
    }

    public var mode: Mode = .shelf
    /// The folder the shelf shows, relative to `Reference/`; "" is the top shelf.
    public private(set) var folder = ""
    /// Narrows the shelf to titles carrying every word typed, in the open folder and the folders under it.
    public var filter = ""
    /// A line to reveal once a note opens (from search).
    public var pendingLine: Int?
    /// A note whose cover picker the shelf opens once it shows (`--reference-cover=Title`, for screenshots).
    public var pendingCoverPicker: String?
    /// Every note, whichever folder it is in.
    public private(set) var notes: [ReferenceNote] = []
    /// Every folder at every depth, a parent before its children.
    public private(set) var folders: [ReferenceFolder] = []
    /// Sidecar key → what the reader chose.
    public private(set) var choices: [String: CoverChoice] = [:]
    /// Whether the folder has been listed once (the shelf says nothing until then).
    public private(set) var hasLoaded = false
    /// Whether the tab's page is on screen (`ReferencePage` sets it).
    @ObservationIgnored var isShown = false
    public var lastError: String?
    public var sort: ReferenceSort {
        didSet { defaults.set(sort.rawValue, forKey: ReferenceSort.key) }
    }

    public let library: NotebookLibrary
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// The last listing's stats by key, to recognise a rename made outside the app.
    @ObservationIgnored private var previousStats: [String: (mtime: Double, size: Int)]?
    /// The folder `previousStats` describes: a folder switch is no rename.
    @ObservationIgnored private var listedRoot: URL?
    @ObservationIgnored private lazy var provider = ReferenceSearchProvider(library: library)

    public init(library: NotebookLibrary, defaults: UserDefaults = .standard) {
        self.library = library
        self.defaults = defaults
        sort = defaults.string(forKey: ReferenceSort.key).flatMap(ReferenceSort.init(rawValue:)) ?? .title
    }

    public func makeRootView() -> AnyView { AnyView(ReferencePage(section: self)) }

    public var searchProvider: (any SearchProvider)? { provider }

    public func makeSettingsPane() -> AnyView? { AnyView(ReferenceSettingsPane(section: self)) }

    public func navigate(to route: SectionRoute) {
        guard route.path.hasPrefix(NotesFolder.referenceDirectoryName + "/") else { return }
        open(path: route.path, line: route.line)
    }

    /// Turning away puts the note back and shuts the folder: the tab always opens on the top shelf.
    public func didLeaveTab() {
        mode = .shelf
        filter = ""
        folder = ""
    }

    public func start() {
        guard listener == nil else { return }
        let stream = library.folderChanges
        // Every save anywhere yields here; while the tab is hidden the shelf is not
        // re-listed (a walk of Reference/ and a coordinated read of the sidecar each
        // time), since the page reloads as it appears.
        listener = Task { [weak self] in
            for await _ in stream {
                guard let self, self.isShown || !self.hasLoaded else { continue }
                self.scheduleReload()
            }
        }
        scheduleReload()
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        reloadTask?.cancel()
    }

    // MARK: The shelf

    private var filterWords: [String] { filter.lowercased().split(separator: " ").map(String.init) }

    /// The notes as the shelf shows them, in the chosen order: those in the open folder
    /// or, with a filter typed, those anywhere under it whose titles carry every word.
    public var shelf: [ReferenceNote] {
        let words = filterWords
        guard !words.isEmpty else { return sorted(notes.filter { $0.folder == folder }) }
        return sorted(notes.filter { note in
            guard ReferenceFolder.contains(folder, note.folder) else { return false }
            let title = note.title.lowercased()
            return words.allSatisfy { title.contains($0) }
        })
    }

    /// The folders the shelf shows, ahead of the notes: those in the open folder or, with
    /// a filter typed, those anywhere under it whose names carry every word. "Recent"
    /// goes by the newest note inside.
    public var shelfFolders: [ReferenceFolder] {
        let words = filterWords
        let shown = words.isEmpty ? folders.filter { $0.parent == folder } : folders.filter { candidate in
            guard candidate.key != folder, ReferenceFolder.contains(folder, candidate.key) else { return false }
            let name = candidate.name.lowercased()
            return words.allSatisfy { name.contains($0) }
        }
        let byName = shown.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard sort == .edited else { return byName }
        let newest = Dictionary(uniqueKeysWithValues: byName.map { ($0.key, notes(under: $0.key).map(\.modified).max() ?? .distantPast) })
        // A stable sort: folders edited at the same moment (or empty) stay in name order.
        return byName.enumerated().sorted { a, b in
            let x = newest[a.element.key] ?? .distantPast, y = newest[b.element.key] ?? .distantPast
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }

    private func sorted(_ shown: [ReferenceNote]) -> [ReferenceNote] {
        switch sort {
        case .title: return shown.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .edited: return shown.sorted { $0.modified > $1.modified }
        }
    }

    /// Every note in `key` and in the folders under it.
    public func notes(under key: String) -> [ReferenceNote] { notes.filter { ReferenceFolder.contains(key, $0.folder) } }

    /// The first few notes of a folder, in the shelf's order, for the covers its box shows.
    public func previews(for target: ReferenceFolder, limit: Int = 4) -> [ReferenceNote] {
        Array(sorted(notes(under: target.key)).prefix(limit))
    }

    /// The open folder; nil on the top shelf.
    public var openFolder: ReferenceFolder? { folder.isEmpty ? nil : ReferenceFolder(key: folder) }

    /// The folders the open one lies in, outermost first ("Cooking" for "Cooking/Baking").
    public var crumbs: [ReferenceFolder] {
        var out: [ReferenceFolder] = []
        var key = ReferenceFolder.parent(of: folder)
        while !key.isEmpty {
            out.insert(ReferenceFolder(key: key), at: 0)
            key = ReferenceFolder.parent(of: key)
        }
        return out
    }

    /// A folder's path as read from the open one: "Baking" for "Cooking/Baking" seen from "Cooking".
    public func trail(to key: String) -> String {
        ReferenceFolder.trail(!folder.isEmpty && key.hasPrefix(folder + "/") ? String(key.dropFirst(folder.count + 1)) : key)
    }

    /// Whether the open folder may hold another: folders stop `referenceFolderDepth` deep.
    public var canAddFolder: Bool { ReferenceFolder.depth(of: folder) < NotesFolder.referenceFolderDepth }

    public func cover(for note: ReferenceNote) -> ResolvedCover {
        ReferenceCover.resolve(title: note.title, choice: choices[note.key] ?? CoverChoice())
    }

    public func note(atPath path: String) -> ReferenceNote? { notes.first { $0.path == path } }

    /// Open a note; the way back from it is the shelf of the folder it is filed in.
    public func open(path: String, line: Int? = nil) {
        let path = path.precomposedStringWithCanonicalMapping
        pendingLine = line
        folder = ReferenceFolder.parent(of: ReferenceNote.key(forPath: path))
        mode = .note(path)
    }

    public func showShelf() {
        mode = .shelf
        pendingLine = nil
    }

    /// Show a folder's shelf ("" is the top one).
    public func showFolder(_ key: String) {
        folder = key.precomposedStringWithCanonicalMapping
        filter = ""
        showShelf()
    }

    func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    /// List the folder and read the sidecar off the main actor.
    public func reload() async {
        let root = library.folder
        if listedRoot != root.root { previousStats = nil; listedRoot = root.root }
        let listed = await Task.detached(priority: .utility) { Self.list(root) }.value
        var document = await library.readReferenceCovers()
        let carried = carryOver(listed.notes, document: document)
        if !carried.isEmpty {
            document = (try? await library.updateReferenceCovers { doc in
                carried.reduce(doc) { ReferenceCovers.moving($1.from, to: $1.to, in: $0) }
            }) ?? document
        }
        previousStats = Dictionary(listed.notes.map { ($0.key, (mtime: $0.modified.timeIntervalSince1970, size: $0.size)) },
                                   uniquingKeysWith: { a, _ in a })
        if notes != listed.notes { notes = listed.notes }
        if folders != listed.folders { folders = listed.folders }
        let newChoices = ReferenceCovers.choices(in: document)
        if choices != newChoices { choices = newChoices }
        hasLoaded = true
        // A note deleted or renamed elsewhere while it was open goes back to the shelf.
        if case .note(let path) = mode, !listed.notes.contains(where: { $0.path == path }) { mode = .shelf }
        // A folder that went while it was open: the nearest one above it that is still there.
        var open = folder
        while !open.isEmpty, !listed.folders.contains(where: { $0.key == open }) { open = ReferenceFolder.parent(of: open) }
        if open != folder { folder = open }
    }

    nonisolated static func list(_ folder: NotesFolder) -> (notes: [ReferenceNote], folders: [ReferenceFolder]) {
        func note(_ url: URL, placeholder: Bool) -> ReferenceNote {
            let path = folder.relativePath(of: url)
            let key = ReferenceNote.key(forPath: path)
            let stat = FileIO.stat(url)
            return ReferenceNote(path: path, key: key, title: ReferenceNote.title(forKey: key),
                                 modified: Date(timeIntervalSince1970: stat?.mtime ?? 0), size: stat?.size ?? 0,
                                 isPlaceholder: placeholder)
        }
        let listing = folder.listReference()
        let real = listing.notes.map { note($0, placeholder: false) }
        let known = Set(real.map(\.key))
        let waiting = listing.placeholders.map { note($0, placeholder: true) }.filter { !known.contains($0.key) }
        return (real + waiting, listing.folders.map(ReferenceFolder.init(key:)))
    }

    /// Notes renamed or filed outside the app (Finder, Files), whose covers go with them.
    /// A rename: exactly one customised note gone and exactly one new, uncustomised note
    /// of the same size and age in its place. A folder renamed or moved, or notes filed
    /// by hand: each customised note gone is matched to the one new note with its file
    /// name, size and age. Anything less certain is left alone.
    private func carryOver(_ listed: [ReferenceNote], document: ReferenceCovers.Document) -> [(from: String, to: String)] {
        guard let previous = previousStats else { return [] }
        let entries = ReferenceCovers.choices(in: document)
        let current = Set(listed.map(\.key))
        let vanished = previous.keys.filter { !current.contains($0) && entries[$0] != nil }
        let appeared = listed.filter { previous[$0.key] == nil && entries[$0.key] == nil && !$0.isPlaceholder }
        guard !vanished.isEmpty, !appeared.isEmpty else { return [] }
        func same(_ old: String, _ new: ReferenceNote) -> Bool {
            guard let stat = previous[old] else { return false }
            return stat.size == new.size && abs(stat.mtime - new.modified.timeIntervalSince1970) < 1
        }
        if vanished.count == 1, appeared.count == 1 {
            return same(vanished[0], appeared[0]) ? [(vanished[0], appeared[0].key)] : []
        }
        var pairs: [(from: String, to: String)] = []
        for old in vanished {
            let candidates = appeared.filter { $0.fileName == ReferenceFolder.name(of: old) && same(old, $0) }
            if candidates.count == 1 { pairs.append((old, candidates[0].key)) }
        }
        // Two notes gone that could each be the same new one: neither is certain.
        let claims = Dictionary(grouping: pairs, by: \.to)
        return pairs.filter { claims[$0.to]?.count == 1 }
    }

    // MARK: Changes to notes

    /// The file name a title gets in `folder`, or an error when it has none or is taken there.
    func fileName(forTitle raw: String, in folder: String, except current: String? = nil) throws -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.lowercased().hasSuffix(".md") { title = String(title.dropLast(3)) }
        guard !title.isEmpty else { throw ReferenceError.emptyTitle }
        let name = FileNames.sanitize(title) + ".md"
        let key = ReferenceFolder.join(folder, name).lowercased()
        if let clash = notes.first(where: { $0.key.lowercased() == key && $0.key != current }) {
            throw ReferenceError.exists(clash.title)
        }
        return name
    }

    /// Write a new note headed with its title, in the open folder, and open it.
    @discardableResult
    public func create(title: String) async throws -> String {
        let key = ReferenceFolder.join(folder, try fileName(forTitle: title, in: folder))
        let path = NotesFolder.referenceDirectoryName + "/" + key
        let heading = ReferenceNote.title(forKey: key)
        try await library.createNote(atRelativePath: path, text: "# \(heading)\n\n")
        await reload()
        open(path: path)
        return path
    }

    /// Make a note of a markdown file or a TextBundle, in the open folder, titled with the
    /// file's name ("Recipes 2" when "Recipes" is there already), its pictures copied into
    /// the notebook; `opening` opens it. The file itself is left as it was.
    @discardableResult
    public func importNote(from url: URL, opening: Bool = true) async throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var source = try NoteImport.read(url)
        var title = source.title, n = 2
        var name: String
        while true {
            do { name = try fileName(forTitle: title, in: folder); break }
            catch ReferenceError.exists { title = "\(source.title) \(n)"; n += 1 }
        }
        source.title = ReferenceNote.title(forKey: name)
        let path = NotesFolder.referenceDirectoryName + "/" + ReferenceFolder.join(folder, name)
        try await library.importNote(source, atRelativePath: path)
        await reload()
        if opening { open(path: path) }
        return path
    }

    /// Rename a note's file; its cover goes with it, and a cover it never had chosen
    /// keeps the cloth and pattern its old title gave it (only the monogram follows).
    public func rename(_ note: ReferenceNote, to title: String) async throws {
        let key = ReferenceFolder.join(note.folder, try fileName(forTitle: title, in: note.folder, except: note.key))
        guard key != note.key else { return }
        let newPath = NotesFolder.referenceDirectoryName + "/" + key
        let wasOpen = mode == .note(note.path)
        if wasOpen { mode = .shelf }
        try await library.moveNote(from: note.path, to: newPath)
        let derived = ReferenceCover.derived(title: note.title)
        let oldKey = note.key
        _ = try? await library.updateReferenceCovers { doc in
            if ReferenceCovers.hasEntry(oldKey, in: doc) {
                return ReferenceCovers.moving(oldKey, to: key, in: doc)
            }
            return ReferenceCovers.setting(CoverChoice(cloth: derived.cloth, pattern: derived.pattern), for: key, in: doc)
        }
        await reload()
        if wasOpen { open(path: newPath) }
    }

    /// File a note in another folder ("" is the top shelf). Its cover goes with it (the
    /// title is the same, so a cover never chosen looks the same there), and the store
    /// writes its picture links for the new place.
    public func move(_ note: ReferenceNote, to target: String) async throws {
        guard note.folder != target else { return }
        guard !note.isPlaceholder else { throw ReferenceError.notDownloaded(note.title) }
        guard ReferenceFolder.depth(of: target) <= NotesFolder.referenceFolderDepth else { throw ReferenceError.tooDeep }
        let key = ReferenceFolder.join(target, note.fileName)
        if notes.contains(where: { $0.key.lowercased() == key.lowercased() }) { throw ReferenceError.exists(note.title) }
        let newPath = NotesFolder.referenceDirectoryName + "/" + key
        let before = mode
        if before == .note(note.path) { mode = .shelf }
        do { try await library.moveNote(from: note.path, to: newPath) } catch { mode = before; throw error }
        let oldKey = note.key
        _ = try? await library.updateReferenceCovers { ReferenceCovers.moving(oldKey, to: key, in: $0) }
        await reload()
        if before == .note(note.path) { open(path: newPath) }
    }

    /// Choose a note's cover (an empty choice goes back to the one its title gives).
    public func setCover(_ choice: CoverChoice, for note: ReferenceNote) async {
        choices[note.key] = choice.isEmpty ? nil : choice
        let key = note.key
        do {
            let doc = try await library.updateReferenceCovers { ReferenceCovers.setting(choice, for: key, in: $0) }
            choices = ReferenceCovers.choices(in: doc)
        } catch {
            lastError = "Could not save the cover: \(error.localizedDescription)"
        }
    }

    /// Put a note in the Trash (`permanently`: delete it, where the folder has no Trash).
    public func remove(_ note: ReferenceNote, permanently: Bool = false) async throws {
        if mode == .note(note.path) { mode = .shelf }
        try await library.removeNote(atRelativePath: note.path, permanently: permanently)
        let key = note.key
        _ = try? await library.updateReferenceCovers { ReferenceCovers.removing(key, in: $0) }
        await reload()
    }

    // MARK: Changes to folders

    /// The name a folder gets in `parent`, or an error when it has none or is taken there.
    func folderName(for raw: String, in parent: String, except current: String? = nil) throws -> String {
        // A leading dot would hide the folder from the shelf.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "." }
        guard !trimmed.trimmingCharacters(in: .whitespaces).isEmpty else { throw ReferenceError.emptyFolderName }
        let name = FileNames.sanitize(String(trimmed))
        let key = ReferenceFolder.join(parent, name).lowercased()
        if let clash = folders.first(where: { $0.key.lowercased() == key && $0.key != current }) {
            throw ReferenceError.folderExists(clash.name)
        }
        return name
    }

    /// Make an empty folder in the open one.
    @discardableResult
    public func createFolder(name: String) async throws -> ReferenceFolder {
        guard canAddFolder else { throw ReferenceError.tooDeep }
        let made = ReferenceFolder(key: ReferenceFolder.join(folder, try folderName(for: name, in: folder)))
        try await library.createFolder(atRelativePath: made.path)
        await reload()
        return made
    }

    /// How many levels a folder takes up: 1 by itself, 2 with a folder in it, 3 with one in that.
    func height(of target: ReferenceFolder) -> Int {
        1 + (folders.filter { $0.key.hasPrefix(target.key + "/") }.map { $0.depth - target.depth }.max() ?? 0)
    }

    /// The key `moving` would have in `target` ("" is the top shelf); nil when it is there already.
    private func destination(of moving: ReferenceFolder, in target: String) throws -> String? {
        guard moving.parent != target else { return nil }
        guard !ReferenceFolder.contains(moving.key, target) else { throw ReferenceError.intoItself }
        guard ReferenceFolder.depth(of: target) + height(of: moving) <= NotesFolder.referenceFolderDepth else {
            throw ReferenceError.tooDeep
        }
        let key = ReferenceFolder.join(target, moving.name)
        if folders.contains(where: { $0.key.lowercased() == key.lowercased() }) { throw ReferenceError.folderExists(moving.name) }
        return key
    }

    /// Whether a folder may be filed in `target`: not in itself, and no deeper than folders go.
    public func canMove(_ moving: ReferenceFolder, into target: String) -> Bool {
        (try? destination(of: moving, in: target)) != nil
    }

    /// File a folder, and everything in it, in another ("" is the top shelf).
    public func moveFolder(_ moving: ReferenceFolder, into target: String) async throws {
        guard let key = try destination(of: moving, in: target) else { return }
        try await relocate(moving, to: key)
    }

    public func renameFolder(_ target: ReferenceFolder, to name: String) async throws {
        let key = ReferenceFolder.join(target.parent, try folderName(for: name, in: target.parent, except: target.key))
        guard key != target.key else { return }
        try await relocate(target, to: key)
    }

    /// Move a folder's directory. The covers chosen inside it go with it, and so do the
    /// open folder and the open note when they are in it.
    private func relocate(_ target: ReferenceFolder, to key: String) async throws {
        let old = target.key
        func moved(_ inside: String) -> String { key + inside.dropFirst(old.count) }
        let before = mode
        var reopen: String?
        if case .note(let path) = mode, ReferenceNote.key(forPath: path).hasPrefix(old + "/") {
            reopen = NotesFolder.referenceDirectoryName + "/" + moved(ReferenceNote.key(forPath: path))
            mode = .shelf
        }
        do {
            try await library.moveFolder(from: target.path, to: ReferenceFolder(key: key).path)
        } catch {
            mode = before
            throw error
        }
        _ = try? await library.updateReferenceCovers { ReferenceCovers.movingFolder(old, to: key, in: $0) }
        if !folder.isEmpty, ReferenceFolder.contains(old, folder) { folder = moved(folder) }
        await reload()
        if let reopen { open(path: reopen) }
    }

    /// Put a folder, and every note in it, in the Trash (`permanently`: delete them,
    /// where the notebook's folder has no Trash).
    public func removeFolder(_ target: ReferenceFolder, permanently: Bool = false) async throws {
        if case .note(let path) = mode, ReferenceNote.key(forPath: path).hasPrefix(target.key + "/") { mode = .shelf }
        try await library.removeFolder(atRelativePath: target.path, permanently: permanently)
        let key = target.key
        _ = try? await library.updateReferenceCovers { ReferenceCovers.removingFolder(key, in: $0) }
        if !folder.isEmpty, ReferenceFolder.contains(key, folder) { folder = target.parent }
        await reload()
    }

    // MARK: Filing

    /// Where a note could be filed: every folder but its own, the top shelf ("") first.
    public func destinations(for note: ReferenceNote) -> [String] {
        ([""] + folders.map(\.key)).filter { $0 != note.folder }
    }

    /// Where a folder could be filed: the top shelf ("") and every folder that has the room.
    public func destinations(for moving: ReferenceFolder) -> [String] {
        ([""] + folders.map(\.key)).filter { canMove(moving, into: $0) }
    }

    /// File what was dragged onto a folder (or onto a crumb, "" being the top shelf).
    /// A refusal (a name taken there, a folder too deep) is said on the shelf.
    public func drop(_ items: [ReferenceDrag], into target: String) {
        Task {
            for item in items {
                do {
                    switch item.kind {
                    case .note:
                        if let note = notes.first(where: { $0.key == item.key }) { try await move(note, to: target) }
                    case .folder:
                        if let moving = folders.first(where: { $0.key == item.key }) { try await moveFolder(moving, into: target) }
                    }
                } catch {
                    lastError = error.localizedDescription
                }
            }
        }
    }

    #if canImport(AppKit)
    public func revealInFinder(_ note: ReferenceNote) {
        NSWorkspace.shared.activateFileViewerSelecting([library.folder.url(forRelativePath: note.path)])
    }

    public func revealInFinder(_ target: ReferenceFolder) {
        NSWorkspace.shared.activateFileViewerSelecting([library.folder.url(forRelativePath: target.path)])
    }
    #endif

    // MARK: Sample

    /// Ten made-up notes in an empty `Reference/` folder, for screenshots of a scratch
    /// notebook (`--reference-sample`; `--reference-sample=folders` files five of them in
    /// folders, one two deep). Does nothing when the folder holds a note.
    public func addSampleNotes(folders filed: Bool = false) async {
        await reload()
        guard notes.isEmpty else { return }
        let samples: [(String, String)] = [
            ("Packing List", "- [ ] Passport\n- [ ] Chargers\n- [ ] Toothbrush\n"),
            ("Recipes", "## Weeknight dal\n\nRed lentils, cumin, turmeric, a tin of tomatoes.\n"),
            ("Home Network", "Router in the hall cupboard. Mesh nodes upstairs and in the garage.\n"),
            ("Boiler Manual", "Pressure should sit between 1 and 1.5 bar. Top up with the filling loop.\n"),
            ("Reading List", "- The Dispossessed\n- Piranesi\n- A Psalm for the Wild-Built\n"),
            ("Car", "Service every 15,000 km. Tyres 32 psi front, 30 rear.\n"),
            ("Gift Ideas", "Mum: a good secateurs. Sam: the Lego botanical set.\n"),
            ("Backups", "Time Machine to the NAS nightly; offsite copy on the first of the month.\n"),
            ("Garden", "Plant garlic on the shortest day, harvest on the longest.\n"),
            ("Work Onboarding", "Accounts to ask for, the people to meet, where the docs live.\n"),
        ]
        let homes: [String: String] = filed ? ["Home Network": "Home", "Boiler Manual": "Home", "Backups": "Home",
                                               "Garden": "Home/Outside", "Work Onboarding": "Work"] : [:]
        func key(_ title: String) -> String { ReferenceFolder.join(homes[title] ?? "", title + ".md") }
        for (title, body) in samples {
            try? await library.createNote(atRelativePath: "\(NotesFolder.referenceDirectoryName)/\(key(title))", text: "# \(title)\n\n\(body)")
        }
        let recipes = key("Recipes"), car = key("Car"), garden = key("Garden")
        _ = try? await library.updateReferenceCovers { doc in
            var doc = ReferenceCovers.setting(CoverChoice(symbol: "fork.knife"), for: recipes, in: doc)
            doc = ReferenceCovers.setting(CoverChoice(symbol: "car.fill", cloth: .navy), for: car, in: doc)
            return ReferenceCovers.setting(CoverChoice(symbol: "leaf.fill", cloth: .moss, pattern: .waves), for: garden, in: doc)
        }
        await reload()
    }
}
