import SwiftUI
import FoolscapCore

/// Merges every section's tasks into one list and routes status changes back.
@MainActor
@Observable
public final class TaskAggregator {
    public private(set) var tasks: [TaskItem] = []
    public private(set) var tags: [String] = []
    public var error: String?
    private var providers: [any TaskProvider] = []
    private var listeners: [Task<Void, Never>] = []
    private var reloadTask: Task<Void, Never>?
    /// Where moves register their undo: the window's manager unless a test, which
    /// has no window, hands one in.
    public var undoManager: UndoManager?

    public init() {}

    public func setProviders(_ providers: [any TaskProvider]) {
        listeners.forEach { $0.cancel() }
        self.providers = providers
        listeners = providers.map { provider in
            Task { [weak self] in
                for await _ in provider.changes {
                    guard let self else { return }
                    self.scheduleReload()
                }
            }
        }
        scheduleReload()
    }

    /// Coalesce bursts of change notifications.
    public func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    public func reload() async {
        var all: [TaskItem] = []
        for p in providers {
            do { all += try await p.tasks() } catch { self.error = error.localizedDescription }
        }
        // Every save reloads; an equal assignment would still re-render the Tasks tab
        // and the Today panel hosted in the daily note's editor.
        guard all != tasks else { return }
        tasks = all
        var counts: [String: Int] = [:]
        for t in all { for tag in t.tags { counts[tag, default: 0] += 1 } }
        let sorted = counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
        if sorted != tags { tags = sorted }
    }

    /// Every tag known anywhere: task tags (most used) first, then the given
    /// note-only tags (the library's), for the tag pickers.
    public func knownTags(adding noteTags: [String]) -> [String] {
        var seen = Set<String>()
        return (tags + noteTags).filter { seen.insert($0).inserted }
    }

    /// Tags on tasks still to do, most used first: the Tasks tab filters only on these.
    public var openTags: [String] {
        var counts: [String: Int] = [:]
        for t in tasks where t.status != .completed { for tag in t.tags { counts[tag, default: 0] += 1 } }
        return counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
    }

    /// Tasks in one status section: pen by pen when the lanes sort by pen (unpenned
    /// last), highest priority first within that, otherwise in note order.
    /// Tasks with this status carrying every one of `tags` (all of them when it is empty).
    public func tasks(status: TaskStatus, tags: [String] = [], pens: TaskPens = TaskPens()) -> [TaskItem] {
        // Priority is parsed from the title: once per task, not once per comparison.
        tasks.enumerated()
            .filter { item in item.element.status == status && tags.allSatisfy { item.element.tags.contains($0) } }
            .map { (offset: $0.offset, task: $0.element, rank: pens.laneRank(of: $0.element), priority: $0.element.priority) }
            .sorted { a, b in
                if a.rank != b.rank { return a.rank < b.rank }
                return a.priority != b.priority ? a.priority > b.priority : a.offset < b.offset
            }
            .map(\.task)
    }

    public func setPriority(_ priority: TaskPriority, of task: TaskItem) {
        guard task.priority != priority else { return }
        rename(task, to: TaskLineParser.settingPriority(priority, in: task.title))
    }

    public func rename(_ task: TaskItem, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != task.title, !trimmed.isEmpty, !task.isReadOnly,
              let provider = providers.first(where: { $0.id == task.providerID }) else { return }
        if let i = tasks.firstIndex(where: { $0.id == task.id }) {
            var t = tasks[i]; t.title = trimmed; t.tags = TaskLineParser.tags(in: trimmed); tasks[i] = t
        }
        Task {
            do { try await provider.setTitle(trimmed, of: task) }
            catch { self.error = "Could not edit task: \(error)"; await reload() }
        }
    }

    /// Save edits from the task editor: notes first (they hang off the old title's line), then the title.
    public func update(_ task: TaskItem, title: String, notes: String?) {
        let cleanNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newNotes = (cleanNotes?.isEmpty ?? true) ? nil : cleanNotes
        guard !task.isReadOnly, let provider = providers.first(where: { $0.id == task.providerID }) else { return }
        if let i = tasks.firstIndex(where: { $0.id == task.id }) { tasks[i].notes = newNotes }
        Task {
            do {
                if newNotes != task.notes { try await provider.setNotes(newNotes, of: task) }
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != task.title, !trimmed.isEmpty { try await provider.setTitle(trimmed, of: task) }
            } catch { self.error = "Could not edit task: \(error)" }
            await reload()
        }
    }

    public func addTag(_ tag: String, to task: TaskItem) { addTag(tag, to: [task]) }

    /// Tag several tasks at once (a drop onto a tag chip), taking off any of
    /// `replacing` they carry in the same write (a drop on a pen's chip moves the
    /// task to that pen). Tasks the edit would leave as they are are left alone;
    /// the writes run one after another like `move`.
    public func addTag(_ tag: String, to items: [TaskItem], replacing: [String] = []) {
        let clean = tag.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#")).lowercased()
        guard !clean.isEmpty else { return }
        let edits = items.compactMap { task -> (TaskItem, String, any TaskProvider)? in
            guard !task.isReadOnly, let provider = providers.first(where: { $0.id == task.providerID }) else { return nil }
            let stripped = replacing.filter { $0 != clean }.reduce(task.title) { TaskLineParser.removingTag($1, from: $0) }
            let title = TaskLineParser.addingTag(clean, to: stripped)
            return title == task.title ? nil : (task, title, provider)
        }
        guard !edits.isEmpty else { return }
        for (task, title, _) in edits {
            if let i = tasks.firstIndex(where: { $0.id == task.id }) { tasks[i].title = title; tasks[i].tags = TaskLineParser.tags(in: title) }
        }
        Task {
            for (task, title, provider) in edits {
                do { try await provider.setTitle(title, of: task) }
                catch { self.error = "Could not tag task: \(error)"; await reload(); return }
            }
        }
    }

    public func removeTag(_ tag: String, from task: TaskItem) {
        guard task.tags.contains(tag) else { return }
        rename(task, to: TaskLineParser.removingTag(tag, from: task.title))
    }

    public func move(_ task: TaskItem, to status: TaskStatus) { move([task], to: status) }

    /// Take a task out of its note, line, notes and all (the row menu's Remove Task, offered
    /// for tasks in Tasks.md: a pulled Jira issue's task goes without touching the issue). ⌘Z
    /// puts the text back on its line; the undo is registered now, so one in flight sees it as
    /// the redo, and reads what to put back from a box the write fills.
    public func remove(_ task: TaskItem) {
        guard !task.isReadOnly, let provider = providers.first(where: { $0.id == task.providerID }) else { return }
        let removed = RemovedBox()
        if let undo = undoManager ?? TaskUndo.manager, undo.groupsByEvent || undo.groupingLevel > 0 {
            undo.registerUndo(withTarget: self) { aggregator in
                guard let cut = removed.value else { return }
                aggregator.restore(cut, with: provider)
            }
            undo.setActionName("Remove Task")
        }
        tasks.removeAll { $0.id == task.id }
        Task {
            do { removed.value = try await provider.remove(task) }
            catch { self.error = "Could not remove task: \(error)"; await reload() }
        }
    }

    /// The undo of `remove`: the text goes back on its line, and the redo removes it again.
    private func restore(_ removed: RemovedTask, with provider: any TaskProvider) {
        if let undo = undoManager ?? TaskUndo.manager, undo.groupsByEvent || undo.groupingLevel > 0 {
            undo.registerUndo(withTarget: self) { $0.remove(removed.task) }
            undo.setActionName("Remove Task")
        }
        Task {
            do { try await provider.restore(removed) }
            catch { self.error = "Could not put the task back: \(error)" }
            await reload()
        }
    }

    private final class RemovedBox: @unchecked Sendable { var value: RemovedTask? }

    /// ⌘Z after a move puts each task back where it was (its id outlives the
    /// mark, so the row is found again), and that move registers the redo.
    private func registerUndo(for moved: [TaskItem], movedTo status: TaskStatus) {
        // A manager that groups by hand (a test's) raises outside a group.
        guard let undo = undoManager ?? TaskUndo.manager, undo.groupsByEvent || undo.groupingLevel > 0 else { return }
        let before = moved.map { ($0.id, $0.status) }
        undo.registerUndo(withTarget: self) { aggregator in
            for (previous, ids) in Dictionary(grouping: before, by: \.1).mapValues({ $0.map(\.0) }) {
                let items = aggregator.tasks.filter { ids.contains($0.id) }
                aggregator.move(items, to: previous)
            }
        }
        undo.setActionName(TaskUndo.actionName(for: status, from: moved.count == 1 ? moved[0].status : nil))
    }

    /// Several tasks at once (a selection or a multi-task drag). The writes run one
    /// after another, since tasks from the same note edit the same document.
    public func move(_ items: [TaskItem], to status: TaskStatus) {
        let moves = items.compactMap { task -> (TaskItem, any TaskProvider)? in
            guard task.status != status, !task.isReadOnly,
                  let provider = providers.first(where: { $0.id == task.providerID }) else { return nil }
            return (task, provider)
        }
        guard !moves.isEmpty else { return }
        registerUndo(for: moves.map(\.0), movedTo: status)
        // Optimistic: update the list now, the files catch up.
        for (task, _) in moves {
            if let i = tasks.firstIndex(where: { $0.id == task.id }) { tasks[i].status = status }
        }
        Task {
            for (task, provider) in moves {
                do { try await provider.setStatus(status, of: task) }
                catch { self.error = "Could not update task: \(error)"; await reload(); return }
            }
        }
    }
}
