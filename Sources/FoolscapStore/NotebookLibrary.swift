#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import FoolscapCore

/// The store's front door: the folder, the index, the open documents and the
/// watcher, plus autosave.
@MainActor
@Observable
public final class NotebookLibrary {
    public private(set) var folder: NotesFolder
    public private(set) var index: SearchIndex
    public private(set) var documents: [String: NoteDocument] = [:]
    /// Days that have a note on disk (or a placeholder), newest last.
    public private(set) var days: [DayKey] = []
    /// Bumped whenever the index changed (rescan, save).
    public private(set) var indexVersion = 0
    /// Bumped when every open document was thrown away (folder switch, restore):
    /// editors keyed on it rebuild instead of keeping a stale text storage.
    public private(set) var generation = 0
    public private(set) var lastError: String?
    /// Every tag in the index, most used first; refreshed off the main actor
    /// whenever the index changes, so completion never queries SQLite on a keystroke.
    public private(set) var knownTags: [String] = []

    private(set) var watcher: FolderWatcher?
    private var saveTask: Task<Void, Never>?
    /// The save in progress; the next one waits for it.
    private var saveChain: Task<Void, Never>?
    private let writer = NoteWriter()
    /// The last scan requested; the next one waits for it.
    private var scanChain: Task<Void, Never>?
    /// A scan waiting for the one before it, which new requests can join.
    private var queuedScan: (id: Int, full: Bool, task: Task<Void, Never>)?
    private var scanID = 0
    private var changeContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var folderContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Where each folder's index lives: Application Support, or a temporary
    /// file in tests so they leave nothing behind.
    private let indexPath: (NotesFolder) -> String

    public init(folder: NotesFolder, indexPath: @escaping (NotesFolder) -> String = SearchIndex.defaultPath(for:)) throws {
        self.folder = folder
        self.indexPath = indexPath
        try folder.ensureLayout()
        index = try SearchIndex(path: indexPath(folder))
        startWatching()
        Task { await rescan() }
    }

    /// Switch to another folder (contents are not moved here; see `migrate`).
    public func open(folder newFolder: NotesFolder) throws {
        flushAll()
        watcher?.stop()
        try newFolder.ensureLayout()
        folder = newFolder
        index = try SearchIndex(path: indexPath(newFolder))
        documents.removeAll()
        knownTags = []
        generation += 1
        startWatching()
        Task { await rescan() }
    }

    // MARK: Restore

    /// Before a backup is unpacked over the folder: save everything, stop
    /// reacting to file changes and forget the open documents.
    public func suspendForRestore() {
        flushAll()
        watcher?.stop()
        watcher = nil
        documents.removeAll()
    }

    /// After the files (and index) were replaced: watch again, make every
    /// editor reload, and reconcile the index with what is now on disk.
    public func resumeAfterRestore() async {
        generation += 1
        startWatching()
        await rescan()
        await refreshDays()
        notifyChanged()
    }

    private func startWatching() {
        watcher = FolderWatcher(root: folder.root, watchedSubdirectories: [folder.dailyDirectory]) { [weak self] in
            Task { @MainActor in await self?.externalChange() }
        }
        watcher?.start()
    }

    /// A stream that yields whenever notes or tasks may have changed.
    public var changes: AsyncStream<Void> {
        // Events carry nothing, so a listener still busy with the last one needs only
        // one more: a burst of saves coalesces instead of queueing a reload each.
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            changeContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.changeContinuations[id] = nil }
            }
        }
    }

    /// A stream that yields whenever anything in the folder may have changed, the index
    /// or not: every `changes` event plus each external change the watcher reports (a
    /// sidecar the other device wrote changes no note, so `changes` stays quiet for it).
    public var folderChanges: AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            folderContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.folderContinuations[id] = nil }
            }
        }
    }

    private func notifyChanged() {
        indexVersion += 1
        for c in changeContinuations.values { c.yield() }
        notifyFolderChanged()
        refreshTags()
    }

    private func notifyFolderChanged() {
        for c in folderContinuations.values { c.yield() }
    }

    private func refreshTags() {
        let index = self.index
        let version = indexVersion
        Task { [weak self] in
            let tags = await Task.detached(priority: .utility) { (try? index.allTags()) ?? [] }.value
            guard let self, self.indexVersion == version, self.knownTags != tags else { return }
            self.knownTags = tags
        }
    }

    // MARK: Documents

    /// The document for a day, loading in the background if it is new: show it
    /// once `isLoaded` (or `isDownloading`) is set.
    public func document(forDay day: DayKey) -> NoteDocument {
        let url = folder.url(for: day)
        let path = folder.relativePath(of: url)
        if let d = documents[path] { return d }
        let d = NoteDocument(path: path, url: url, day: day)
        documents[path] = d
        Task { await d.loadIfNeeded(template: Self.template(for: day)) }
        return d
    }

    /// The document for a day with its text in place.
    public func loadedDocument(forDay day: DayKey) async -> NoteDocument {
        let d = document(forDay: day)
        await d.loadIfNeeded(template: Self.template(for: day))
        return d
    }

    /// Any note by relative path, with its text in place (for task write-backs).
    public func loadedDocument(atRelativePath rawPath: String) async -> NoteDocument {
        let path = rawPath.precomposedStringWithCanonicalMapping
        let d: NoteDocument
        if let existing = documents[path] {
            d = existing
        } else {
            d = NoteDocument(path: path, url: folder.url(forRelativePath: path), day: folder.day(forRelativePath: path))
            documents[path] = d
        }
        await d.loadIfNeeded(template: path == NotesFolder.tasksFileName ? NotesFolder.tasksTemplate : (d.day.map(Self.template) ?? ""))
        return d
    }

    /// Any note by relative path, loading in the background if it is new: show it once
    /// `isLoaded` (or `isDownloading`) is set. A missing file loads as empty text.
    public func document(atRelativePath rawPath: String) -> NoteDocument {
        let path = rawPath.precomposedStringWithCanonicalMapping
        if let d = documents[path] { return d }
        let d = NoteDocument(path: path, url: folder.url(forRelativePath: path), day: folder.day(forRelativePath: path))
        documents[path] = d
        Task { await d.loadIfNeeded(template: "") }
        return d
    }

    private static func template(for day: DayKey) -> String { "# \(day.longTitle)\n\n" }

    // MARK: Whole notes

    /// Write a new note at `path` (relative). Refuses to replace a file that is there.
    public func createNote(atRelativePath rawPath: String, text: String) async throws {
        let path = rawPath.precomposedStringWithCanonicalMapping
        let url = folder.url(forRelativePath: path), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
            try FileIO.write(Data(text.utf8), to: url, presenter: presenter)
        }.value
        await rescan()
    }

    /// Move a note to `newPath` (relative), saving its edits first. Refuses to replace a
    /// file that is there. The old document is dropped: open the new path afterwards.
    /// A note that lands in another folder has its picture links written for where it
    /// now is (`RelativeLinks`).
    public func moveNote(from rawOld: String, to rawNew: String) async throws {
        let old = rawOld.precomposedStringWithCanonicalMapping, new = rawNew.precomposedStringWithCanonicalMapping
        await save()
        let from = folder.url(forRelativePath: old), to = folder.url(forRelativePath: new), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            try Self.moveItem(from: from, to: to, presenter: presenter)
            Self.relink(to, movedFrom: old, to: new, folder: nil, presenter: presenter)
        }.value
        documents[old] = nil
        await rescan()
    }

    /// Put a note in the Trash (`permanently`: delete it outright, for a file provider
    /// that has no Trash), saving its edits first so nothing typed is lost with it.
    public func removeNote(atRelativePath rawPath: String, permanently: Bool = false) async throws {
        let path = rawPath.precomposedStringWithCanonicalMapping
        await save()
        let url = folder.url(forRelativePath: path), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            try Self.removeItem(at: url, permanently: permanently, presenter: presenter)
        }.value
        documents[path] = nil
        await rescan()
    }

    // MARK: Folders of notes

    /// Make an empty folder at `path` (relative). Refuses when something is there already.
    public func createFolder(atRelativePath rawPath: String) async throws {
        let url = folder.url(forRelativePath: rawPath.precomposedStringWithCanonicalMapping), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
            var coordError: NSError?
            var result: Result<Void, Error> = .success(())
            NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: [], error: &coordError) { u in
                result = Result { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
            }
            if let coordError { throw coordError }
            try result.get()
        }.value
        notifyFolderChanged()
    }

    /// Move a folder of notes, and everything in it, to `newPath` (relative), saving
    /// every edit first. Refuses to replace anything that is there. The documents under
    /// the old path are dropped, and each note's picture links are written for where it
    /// now is: a picture that moved with the folder is followed, one left behind (in
    /// `Attachments/`) is reached from the new depth.
    public func moveFolder(from rawOld: String, to rawNew: String) async throws {
        let old = rawOld.precomposedStringWithCanonicalMapping, new = rawNew.precomposedStringWithCanonicalMapping
        await save()
        let from = folder.url(forRelativePath: old), to = folder.url(forRelativePath: new), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            try Self.moveItem(from: from, to: to, presenter: presenter)
            // Relative paths from the path-based enumerator, as in `notebookFiles`.
            guard let items = FileManager.default.enumerator(atPath: to.path) else { return }
            while let rel = items.nextObject() as? String {
                guard rel.hasSuffix(".md"), !(rel as NSString).lastPathComponent.hasPrefix("."),
                      items.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
                let suffix = "/" + rel.precomposedStringWithCanonicalMapping
                Self.relink(to.appendingPathComponent(rel), movedFrom: old + suffix, to: new + suffix,
                            folder: (old, new), presenter: presenter)
            }
        }.value
        dropDocuments(under: old)
        await rescan()
        notifyFolderChanged()
    }

    /// Put a folder of notes, and everything in it, in the Trash (`permanently`: delete
    /// it outright), saving every edit first.
    public func removeFolder(atRelativePath rawPath: String, permanently: Bool = false) async throws {
        let path = rawPath.precomposedStringWithCanonicalMapping
        await save()
        let url = folder.url(forRelativePath: path), presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            try Self.removeItem(at: url, permanently: permanently, presenter: presenter)
        }.value
        dropDocuments(under: path)
        await rescan()
        notifyFolderChanged()
    }

    private func dropDocuments(under directory: String) {
        for path in documents.keys where path.hasPrefix(directory + "/") { documents[path] = nil }
    }

    /// A coordinated move of a file or a folder that replaces nothing.
    nonisolated private static func moveItem(from: URL, to: URL, presenter: NSFilePresenter?) throws {
        // A rename that only changes case is the same file on a case-insensitive volume.
        let sameFile = from.path.lowercased() == to.path.lowercased()
        guard sameFile || !FileManager.default.fileExists(atPath: to.path) else { throw CocoaError(.fileWriteFileExists) }
        var coordError: NSError?
        var result: Result<Void, Error> = .success(())
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        coordinator.coordinate(writingItemAt: from, options: .forMoving, writingItemAt: to, options: .forReplacing,
                               error: &coordError) { a, b in
            result = Result {
                try FileManager.default.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: a, to: b)
                coordinator.item(at: a, didMoveTo: b)
            }
        }
        if let coordError { throw coordError }
        try result.get()
    }

    nonisolated private static func removeItem(at url: URL, permanently: Bool, presenter: NSFilePresenter?) throws {
        var coordError: NSError?
        var result: Result<Void, Error> = .success(())
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: .forDeleting, error: &coordError) { u in
            result = Result {
                if permanently { try FileManager.default.removeItem(at: u) }
                else { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            }
        }
        if let coordError { throw coordError }
        try result.get()
    }

    /// Rewrite the picture links of the note now at `url` for its move from `old` to
    /// `new` (relative paths), keeping the file's date: filing a note is not editing it,
    /// and the shelf's "Recent" order goes by that date. A note with no link to change,
    /// or one that is not UTF-8, is left as it is.
    nonisolated private static func relink(_ url: URL, movedFrom old: String, to new: String,
                                           folder: (from: String, to: String)?, presenter: NSFilePresenter?) {
        guard let data = try? FileIO.read(url, presenter: presenter), let text = String(data: data, encoding: .utf8) else { return }
        let fixed = RelativeLinks.relinked(text, noteMovedFrom: old, to: new, folder: folder)
        guard fixed != text else { return }
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
        guard (try? FileIO.write(Data(fixed.utf8), to: url, presenter: presenter)) != nil, let modified else { return }
        try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    /// The Reference covers' sidecar as it is on disk, read off the main actor.
    public func readReferenceCovers() async -> ReferenceCovers.Document {
        let folder = self.folder, presenter = watcher
        return await Task.detached(priority: .utility) { ReferenceCovers.read(folder, presenter: presenter) }.value
    }

    /// Change the Reference covers' sidecar (read, change, write back) off the main
    /// actor; our own write is not reported back by the watcher. Returns the result.
    @discardableResult
    public func updateReferenceCovers(_ change: @escaping @Sendable (ReferenceCovers.Document) -> ReferenceCovers.Document) async throws -> ReferenceCovers.Document {
        let folder = self.folder, presenter = watcher
        return try await Task.detached(priority: .userInitiated) {
            try ReferenceCovers.update(folder, presenter: presenter, change)
        }.value
    }

    /// Add a task to the Tasks file and save. With `skipIfPresent`, a task whose
    /// content key already appears in the file is not added again (the Scribe
    /// sync relies on this after its own state is lost). Returns whether a line
    /// was written.
    @discardableResult
    public func addStandaloneTask(_ text: String, status: TaskStatus = .notStarted, notes: String? = nil,
                                  skipIfPresent: Bool = false) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let doc = await loadedDocument(atRelativePath: NotesFolder.tasksFileName)
        if skipIfPresent, doc.containsTask(withKey: TaskItem.contentKey(for: trimmed)) { return false }
        doc.appendTaskLine(trimmed, status: status, notes: notes)
        await save()
        return true
    }

    /// Change the mark of the task in Tasks.md with this content key (else the
    /// open one whose title starts with `titlePrefix`): a Jira issue's task sent
    /// back to To do from its tab, or lifted into Today again. Returns nil when
    /// Tasks.md has no such task, else whether a line was rewritten.
    public func setStandaloneTaskStatus(_ status: TaskStatus, key: String, titlePrefix: String? = nil) async -> Bool? {
        let doc = await loadedDocument(atRelativePath: NotesFolder.tasksFileName)
        guard let changed = doc.setTaskStatus(status, forKey: key, orTitlePrefix: titlePrefix) else { return nil }
        if changed { await save() }
        return changed
    }

    /// Delete the task in Tasks.md with this content key (else the open one whose
    /// title starts with `titlePrefix`) and its notes: undoing a Jira sun that
    /// wrote it. Returns whether a line went.
    public func removeStandaloneTask(key: String, titlePrefix: String? = nil) async -> Bool {
        let doc = await loadedDocument(atRelativePath: NotesFolder.tasksFileName)
        guard doc.removeTaskLine(forKey: key, orTitlePrefix: titlePrefix) else { return false }
        await save()
        return true
    }

    /// One-off, for the Today panel's change from the `#today` tag to the `[/]`
    /// status: every open task tagged #today gets the mark and loses the tag.
    /// Completed ones are history and keep it. Idempotent; returns the number
    /// of lines rewritten.
    @discardableResult
    public func migrateTodayTagToStatus() async -> Int {
        await rescan()
        let index = self.index
        let tasks = await Task.detached(priority: .utility) { (try? index.tasks()) ?? [] }.value
        var changed = 0
        for task in tasks where task.tags.contains("today") && task.status.isOpen {
            let doc = await loadedDocument(atRelativePath: task.source.path)
            // The mark first (the content key is unchanged by it), then the title.
            guard (try? doc.replaceTaskMark(line: task.source.line, expectedKey: task.contentKey, with: .today)) != nil else { continue }
            try? doc.replaceTaskTitle(line: task.source.line, expectedKey: task.contentKey,
                                      with: TaskLineParser.removingTag("today", from: task.title))
            changed += 1
        }
        if changed > 0 { await save() }
        return changed
    }

    /// Whether `rescan` indexes the Scribe transcripts under `Scribe/`. Off by
    /// default; the Scribe section switches it on, and switching it off purges
    /// the rows on the next scan.
    public var indexesScribe = false {
        didSet { if oldValue != indexesScribe { Task { await rescan() } } }
    }

    /// Whether `rescan` indexes the highlight books under `Highlights/`; the
    /// Highlights section switches it on, like `indexesScribe`.
    public var indexesHighlights = false {
        didSet { if oldValue != indexesHighlights { Task { await rescan() } } }
    }

    /// Whether `rescan` indexes the notes under `Reference/`; the Reference section
    /// switches it on, like `indexesScribe`.
    public var indexesReference = false {
        didSet { if oldValue != indexesReference { Task { await rescan() } } }
    }

    /// Drop documents that are saved, loaded and held by nothing but this table, to
    /// bound memory and the work each folder change does. One an editor shows, or one
    /// a write-back is still editing, has another reference and stays; so runs after
    /// every save too, and a document opened for a task tick or a highlights import
    /// does not stay resident until the next day switch.
    public func releaseDocuments(except keep: Set<String> = []) {
        for path in Array(documents.keys) where !keep.contains(path) {
            // No local reference to the document here, or it would never be unique.
            let saved = documents[path].map { !$0.isDirty && $0.isLoaded } ?? false
            if saved, isKnownUniquelyReferenced(&documents[path]) { documents[path] = nil }
        }
    }

    // MARK: Saving

    /// Call after any edit; saves one second after the last call.
    public func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    /// Write and index every dirty document off the main actor. Saves run one
    /// after another, so the index sees them in order.
    public func save() async {
        saveTask?.cancel()
        let previous = saveChain
        let task = Task { [weak self] in
            await previous?.value
            await self?.performSave()
        }
        saveChain = task
        await task.value
    }

    private func performSave() async {
        let pending = documents.values.compactMap { doc in doc.prepareSave().map { (doc, $0) } }
        guard !pending.isEmpty else { return }
        let outcomes = await writer.write(pending.map(\.1), presenter: watcher, index: index)
        finish(pending, outcomes)
    }

    /// Synchronous save, for app termination, folder switches and restores:
    /// waits for any write in progress, then writes on the calling thread.
    public func flushAll() {
        saveTask?.cancel()
        let pending = documents.values.compactMap { doc in doc.prepareSave().map { (doc, $0) } }
        guard !pending.isEmpty else { return }
        finish(pending, writer.writeNow(pending.map(\.1), presenter: watcher, index: index))
    }

    private func finish(_ pending: [(NoteDocument, SaveSnapshot)], _ outcomes: [NoteWriter.Outcome]) {
        var wrote = false
        for ((doc, snapshot), outcome) in zip(pending, outcomes) {
            switch outcome {
            case .written(let stat, let indexError):
                doc.finishSave(snapshot, stat: stat)
                wrote = true
                if let indexError { lastError = "Index error: \(indexError)" }
            case .failed(let error):
                doc.failSave(snapshot)
                lastError = "Could not save \(doc.path): \(error)"
            }
        }
        if wrote {
            Task { await refreshDays() }
            notifyChanged()
            // Once this pass's own references are gone, the written documents nobody holds go.
            Task { @MainActor [weak self] in self?.releaseDocuments() }
        }
    }

    // MARK: Scanning

    /// Look for changes the watcher may not have reported: the phone calls this
    /// when it comes to the front, since iCloud can land files while it is away.
    public func checkForExternalChanges() async { await externalChange() }

    /// The appearance file in the folder (`AppearanceSync.fileName`), read off the main actor.
    public func readAppearance() async -> AppearanceSettings? {
        let root = folder.root, presenter = watcher
        return await Task.detached(priority: .utility) { AppearanceSync.read(root: root, presenter: presenter) }.value
    }

    /// Write the appearance file unless it already says the same; our own write is
    /// not reported back by the watcher.
    public func writeAppearance(_ settings: AppearanceSettings) async {
        let root = folder.root, presenter = watcher
        await Task.detached(priority: .utility) { _ = try? AppearanceSync.write(settings, root: root, presenter: presenter) }.value
    }

    /// Something changed in the folder. Every open document is checked off the
    /// main actor (a stat first, a coordinated read only when it moved), then
    /// the index catches up.
    private func externalChange() async {
        let docs = Array(documents.values)
        let targets = docs.map { (url: $0.url, known: $0.knownStat, loaded: $0.isLoaded || $0.isDownloading) }
        let presenter = watcher
        let checks = await Task.detached(priority: .utility) {
            targets.map { t -> (DiskRead?, ConflictVersions) in
                let conflicts = ConflictVersions(NSFileVersion.unresolvedConflictVersionsOfItem(at: t.url) ?? [])
                guard t.loaded else { return (nil, conflicts) }
                if let known = t.known, FileIO.stat(t.url) == known { return (nil, conflicts) }
                return (DiskRead.read(t.url, presenter: presenter), conflicts)
            }
        }.value
        for (doc, check) in zip(docs, checks) {
            if let read = check.0 { doc.applyExternal(read) }
            doc.setConflicts(check.1.versions)
        }
        await rescan()
        notifyFolderChanged()
    }

    /// Copy the notebook into a new folder, verify, and switch to it. The old
    /// folder is left untouched.
    public func migrate(to newRoot: URL) async throws {
        flushAll()
        let source = folder
        let target = NotesFolder(root: newRoot)
        try target.ensureLayout()
        try await Task.detached(priority: .userInitiated) {
            try Self.copyNotebookFiles(from: source, to: target)
        }.value
        try open(folder: target)
    }

    /// Synchronous copy with read-back verification (runs off the main actor).
    /// Covers the note directories and the root-level files such as Tasks.md.
    nonisolated private static func copyNotebookFiles(from source: NotesFolder, to target: NotesFolder) throws {
        let fm = FileManager.default
        for (file, rel) in NotesFolder.notebookFiles(under: source.root) {
            let dest = target.root.appendingPathComponent(rel)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try FileIO.read(file)
            if let existing = try? FileIO.read(dest), FileIO.hash(existing) == FileIO.hash(data) { continue }
            try FileIO.write(data, to: dest)
            guard let back = try? FileIO.read(dest), FileIO.hash(back) == FileIO.hash(data) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    /// Bring the index up to date with the folder. File IO and hashing run off
    /// the main actor; the index is thread-safe. Scans run one after another,
    /// and a request joins a scan that is queued but not yet started, so a
    /// burst of change notifications costs one extra scan, and every caller
    /// returns with the index and day list current.
    public func rescan(full: Bool = false) async {
        if let queued = queuedScan, queued.full || !full { return await queued.task.value }
        let previous = scanChain
        scanID += 1
        let id = scanID
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if self.queuedScan?.id == id { self.queuedScan = nil }
            await self.performRescan(full: full)
        }
        queuedScan = (id, full, task)
        scanChain = task
        await task.value
    }

    private func performRescan(full: Bool) async {
        let folder = self.folder
        let index = self.index
        let includeScribe = indexesScribe
        let includeHighlights = indexesHighlights
        let includeReference = indexesReference
        let task = Task.detached(priority: .utility) { () -> Bool in
            var changed = false
            // Swift strings match by canonical equivalence ("Shōgun" with a composed or a
            // decomposed ō), SQLite by bytes: a record is only "the same" when its stored
            // path is byte-identical, or an old spelling would linger beside the new one.
            var known: [Data: SearchIndex.NoteRecord] = [:]
            for r in (try? index.allNoteRecords()) ?? [] { known[Data(r.path.utf8)] = r }
            func record(_ path: String) -> SearchIndex.NoteRecord? { known[Data(path.utf8)] }
            var seen = Set<Data>()
            for entry in folder.listIndexableNotes(includingScribe: includeScribe, includingHighlights: includeHighlights,
                                                        includingReference: includeReference) {
                let path = folder.relativePath(of: entry.url)
                seen.insert(Data(path.utf8))
                guard let stat = FileIO.stat(entry.url) else { continue }
                // A blank hash is a migration asking for the file to be read again.
                if !full, let k = record(path), !k.hash.isEmpty, k.mtime == stat.mtime, k.size == stat.size { continue }
                guard let data = try? FileIO.read(entry.url) else { continue }
                let hash = FileIO.hash(data)
                if !full, let k = record(path), k.hash == hash {
                    // Touched but identical: refresh the stat only.
                    try? index.updateStat(path: path, stat: stat)
                    continue
                }
                try? index.index(path: path, day: entry.day, text: String(decoding: data, as: UTF8.self), stat: stat, hash: hash)
                changed = true
            }
            for (bytes, k) in known where !seen.contains(bytes) {
                try? index.remove(path: k.path)
                changed = true
            }
            return changed
        }
        let changed = await task.value
        await refreshDays()
        if changed || full {
            notifyChanged()
        } else if knownTags.isEmpty {
            refreshTags()   // first scan after launch or a folder switch found nothing new
        }
    }

    public func rebuildIndex() async {
        let index = self.index
        await Task.detached(priority: .userInitiated) { try? index.removeAll() }.value
        await rescan(full: true)
    }

    /// The day list, from a directory listing off the main actor.
    private func refreshDays() async {
        let folder = self.folder
        let days = await Task.detached(priority: .utility) { folder.listDailyNotes().map(\.day) }.value
        guard self.folder == folder, self.days != days else { return }
        self.days = days
    }
}

/// Writes and indexes documents on one serial queue, in the order asked, so an
/// async save and a later synchronous flush can never land out of order.
final class NoteWriter: Sendable {
    enum Outcome: Sendable {
        case written(FileIO.Stat?, indexError: String?)
        case failed(String)
    }

    private let queue = DispatchQueue(label: "foolscap.writer", qos: .userInitiated)

    func write(_ snapshots: [SaveSnapshot], presenter: FolderWatcher?, index: SearchIndex) async -> [Outcome] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.perform(snapshots, presenter: presenter, index: index)) }
        }
    }

    func writeNow(_ snapshots: [SaveSnapshot], presenter: FolderWatcher?, index: SearchIndex) -> [Outcome] {
        queue.sync { Self.perform(snapshots, presenter: presenter, index: index) }
    }

    private static func perform(_ snapshots: [SaveSnapshot], presenter: FolderWatcher?, index: SearchIndex) -> [Outcome] {
        snapshots.map { s in
            do {
                presenter?.noteOwnWrite()
                try FileIO.write(s.data, to: s.url, presenter: presenter)
            } catch {
                return .failed(error.localizedDescription)
            }
            let stat = FileIO.stat(s.url)
            guard let stat else { return .written(nil, indexError: nil) }
            do {
                try index.index(path: s.path, day: s.day, text: String(decoding: s.data, as: UTF8.self), stat: stat, hash: s.hash)
                return .written(stat, indexError: nil)
            } catch {
                return .written(stat, indexError: error.localizedDescription)
            }
        }
    }
}

/// NSFileVersion is not Sendable; these are only read on the main actor after
/// being looked up elsewhere.
struct ConflictVersions: @unchecked Sendable {
    let versions: [NSFileVersion]
    init(_ versions: [NSFileVersion]) { self.versions = versions }
}

