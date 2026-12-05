import SwiftUI
import Network
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// Sync progress and outcome, for the page and the settings pane.
@MainActor
@Observable
public final class JiraSyncStatus {
    public var isRunning = false
    public var phase: String?
    public var lastRun: Date?
    public var lastReport: JiraSyncReport?
    public var lastError: String?
    /// The last pass found no connection; the next one runs when it returns.
    public var isOffline = false
    /// No site, email or token yet: the page points at Settings.
    public var needsCredentials = false
    public init() {}
}

/// Where the API token lives. The site and email are not secrets and sit in
/// the defaults; only the token goes somewhere backups never copy.
public protocol JiraTokenStore: Sendable {
    func token(for email: String) throws -> String?
    func save(token: String, for email: String) throws
    func forget(email: String) throws
}

/// The login keychain: one generic password per email, so it can also be
/// seeded from a Terminal with
/// `security add-generic-password -s com.seanmatheny.foolscap.jira -a <email> -l "Foolscap Jira" -w`.
public struct KeychainTokenStore: JiraTokenStore {
    public static let service = "com.seanmatheny.foolscap.jira"
    public init() {}
    private func item(_ email: String) -> KeychainItem { KeychainItem(service: Self.service, account: email, label: "Foolscap Jira") }
    public func token(for email: String) throws -> String? {
        try item(email).read().map { String(decoding: $0, as: UTF8.self) }
    }
    public func save(token: String, for email: String) throws { try item(email).write(Data(token.utf8)) }
    public func forget(email: String) throws { try item(email).delete() }
}

/// The Jira tab: the issues assigned to the user, grouped by their Jira
/// status, each with a sun that pulls it into Today as a `#jira` task.
@MainActor
@Observable
public final class JiraSection: NotebookSection {
    public static let sectionID = TaskItem.jiraSectionID
    public static let tag = JiraSyncEngine.tag
    public static let defaultSyncMinutes = 60
    public static let siteKey = "jiraSite", emailKey = "jiraEmail", minutesKey = "jiraSyncMinutes"
    public static let projectKey = "jiraProjectKey", epicKey = "jiraEpicKey", boardKey = "jiraBoardID"
    public static let defaultProject = "CPAS", defaultEpic = "CPAS-2", defaultBoard = 1045

    public let id = JiraSection.sectionID
    /// The fifth tab colour is its own: the others are taken by the built-in tabs.
    public let tab = TabAppearance(label: "Jira", systemImage: "checkmark.rectangle.stack", colorIndex: 4, shortcut: "j")

    let library: NotebookLibrary
    public let status = JiraSyncStatus()
    public private(set) var state: JiraState
    public private(set) var credentials: JiraCredentials?

    @ObservationIgnored private let client: any JiraClient
    @ObservationIgnored private let store: any JiraTokenStore
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var engine: JiraSyncEngine?
    @ObservationIgnored private var scheduler: PeriodicScheduler?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    /// Bumped by every pass and by stop, so a cancelled pass reports nothing when it unwinds.
    @ObservationIgnored private var passID = 0
    /// Issues with a write in flight: their row's controls wait.
    public private(set) var busyKeys: Set<String> = []
    public private(set) var isCreating = false
    /// The moves each issue may make, fetched as its row is hovered; cleared by a sync.
    public private(set) var transitionCache: [String: [JiraTransition]] = [:]
    @ObservationIgnored private var transitionFetches: Set<String> = []
    /// Titles of the tasks in Today, kept up with the index: the sun shows whether
    /// an issue's task is there now (the moon elsewhere sends it back to To do).
    public private(set) var todayTitles: [String] = []
    @ObservationIgnored private var todayWatcher: Task<Void, Never>?

    public init(library: NotebookLibrary, client: any JiraClient = JiraCloudClient(), store: any JiraTokenStore = KeychainTokenStore(),
                stateURL: URL = JiraPaths.stateURL, defaults: UserDefaults = .standard) {
        self.library = library; self.client = client; self.store = store; self.stateURL = stateURL; self.defaults = defaults
        state = JiraState.load(from: stateURL)
    }

    // MARK: Settings

    public var site: String { defaults.string(forKey: Self.siteKey) ?? "" }
    public var email: String { defaults.string(forKey: Self.emailKey) ?? "" }

    /// Where a `+` task lands: project, epic and the board whose open sprint it joins.
    public var newTaskDefaults: JiraNewTaskDefaults {
        let project = defaults.string(forKey: Self.projectKey).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultProject
        // An epic left blank in Settings means none; only an unset key takes the default.
        let epic: String? = defaults.object(forKey: Self.epicKey) == nil
            ? Self.defaultEpic : defaults.string(forKey: Self.epicKey).flatMap { $0.isEmpty ? nil : $0 }
        let board = defaults.object(forKey: Self.boardKey) == nil ? Self.defaultBoard : defaults.integer(forKey: Self.boardKey)
        return JiraNewTaskDefaults(projectKey: project, epicKey: epic, boardID: board > 0 ? board : nil)
    }

    /// The project's open epics, offered by the `+` field's epic chip; empty until
    /// a pass has fetched them for the project now set.
    public var epics: [JiraIssue] {
        state.epicsProject == newTaskDefaults.projectKey ? state.epics ?? [] : []
    }

    /// The epic chip's choice, kept as the Settings epic: the next task goes there too.
    public func setEpic(_ key: String?) {
        defaults.set(key ?? "", forKey: Self.epicKey)
    }

    /// The epic's summary when it is among the open ones, else its key.
    public func epicTitle(for key: String) -> String {
        epics.first { $0.key == key }?.summary ?? key
    }

    /// The `+` field's prompt names what the task will get (its epic is on the chip beside it).
    public var newTaskPrompt: String {
        let d = newTaskDefaults
        var parts = ["New \(d.projectKey) task, assigned to you"]
        if d.boardID != nil { parts.append("in the open sprint") }
        return parts.joined(separator: ", ")
    }

    /// Minutes between checks; 0 means only when asked.
    public var syncMinutes: Int {
        defaults.object(forKey: Self.minutesKey) == nil ? Self.defaultSyncMinutes : defaults.integer(forKey: Self.minutesKey)
    }

    /// Called by the settings pane after the interval changes.
    public func settingsChanged() {
        guard scheduler != nil || pathMonitor != nil else { return }
        applySchedule()
    }

    private func applySchedule() {
        scheduler?.stop()
        scheduler = nil
        guard syncMinutes > 0 else { return }
        let s = PeriodicScheduler(identifier: "com.seanmatheny.foolscap.jira-sync") { [weak self] in await self?.runSync() }
        s.start(minutes: syncMinutes)
        scheduler = s
    }

    /// The site as `https://host`, or nil when it is not an address. A Jira Cloud site is
    /// always `name.atlassian.net`: a `.com` ending is put right, since the phone's URL
    /// keyboard offers a `.com` key and that is what lands (found 2026-10-21).
    public static func normalisedSite(_ rawSite: String) -> URL? {
        var host = rawSite.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.contains("://") { host = "https://" + host }
        while host.hasSuffix("/") { host.removeLast() }
        guard var parts = URLComponents(string: host), let name = parts.host, !name.isEmpty else { return nil }
        if name.lowercased().hasSuffix(".atlassian.com") { parts.host = String(name.dropLast(4)) + ".net" }
        return parts.url
    }

    /// The site is normalised to `https://host`; an empty token keeps the one on file.
    public func saveCredentials(site rawSite: String, email rawEmail: String, token: String) throws {
        guard let url = Self.normalisedSite(rawSite) else { throw JiraClientError.invalidResponse("not a site address") }
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = token.isEmpty ? (try? store.token(for: email)) ?? nil : nil
        guard let secret = token.isEmpty ? kept : token, !secret.isEmpty else { throw JiraClientError.unauthorised }
        if !token.isEmpty { try store.save(token: token, for: email) }
        defaults.set(url.absoluteString, forKey: Self.siteKey)
        defaults.set(email, forKey: Self.emailKey)
        credentials = JiraCredentials(site: url, email: email, token: secret)
        status.needsCredentials = false
        status.lastError = nil
        syncNow()
    }

    public func clearCredentials() {
        cancelSync()
        if !email.isEmpty { try? store.forget(email: email) }
        credentials = nil
        status.needsCredentials = true
    }

    /// The credentials on file, read from the defaults and the keychain.
    private func loadCredentials() {
        // A site saved with the wrong ending by an earlier build is put right on the way in.
        if let fixed = Self.normalisedSite(site), fixed.absoluteString != site { defaults.set(fixed.absoluteString, forKey: Self.siteKey) }
        guard let url = URL(string: site), url.host != nil, !email.isEmpty,
              let token = try? store.token(for: email), !token.isEmpty else {
            credentials = nil
            status.needsCredentials = true
            return
        }
        credentials = JiraCredentials(site: url, email: email, token: token)
        status.needsCredentials = false
    }

    /// What the console sees at launch: whether the three pieces are on file (never their values).
    private func logCredentialState() {
        let host = URL(string: site)?.host ?? "none"
        let token: String
        do {
            if let t = try store.token(for: email) { token = t.isEmpty ? "empty" : "present" } else { token = "missing" }
        } catch {
            token = "unreadable (\(error))"
        }
        NSLog("Foolscap Jira: site host %@, email %@, token %@", host, email.isEmpty ? "missing" : "present", token)
    }

    // MARK: Lifecycle

    public func start() {
        guard pathMonitor == nil else { return }
        // `--jira-sample` shows made-up issues for screenshots without touching the keychain
        // (a freshly signed debug build prompts for the token and waits for a click).
        if CommandLine.arguments.contains("--jira-sample") {
            state.issues = Self.sampleIssues
            state.epics = Self.sampleEpics
            state.epicsProject = newTaskDefaults.projectKey
            status.needsCredentials = false
        } else {
            loadCredentials()
            logCredentialState()
        }
        applySchedule()
        watchToday()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, self.status.isOffline else { return }
                self.syncNow()
            }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
        if credentials != nil {
            startupTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.syncNow()
            }
        }
    }

    public func stop() {
        scheduler?.stop()
        scheduler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        todayWatcher?.cancel()
        todayWatcher = nil
        cancelSync()
        engine = nil
    }

    private func engineForSync() -> JiraSyncEngine {
        if let engine { return engine }
        let made = JiraSyncEngine(client: client, stateURL: stateURL, sink: LibraryJiraTaskSink(library: library))
        engine = made
        return made
    }

    public func syncNow() { startSync() }

    /// One pass from the schedule, awaited (it needs to know when it finished).
    func runSync() async { await startSync().value }

    /// Every pass runs as `syncTask`; asking while one runs joins it.
    @discardableResult
    private func startSync() -> Task<Void, Never> {
        if let syncTask { return syncTask }
        passID += 1
        let pass = passID
        let task = Task { [weak self] in
            await self?.performSync(pass: pass)
            guard let self, self.passID == pass else { return }
            self.syncTask = nil
        }
        syncTask = task
        return task
    }

    private func cancelSync() {
        startupTask?.cancel()
        startupTask = nil
        syncTask?.cancel()
        syncTask = nil
        passID += 1
        status.isRunning = false
        status.phase = nil
    }

    private func performSync(pass: Int) async {
        guard let credentials else { status.needsCredentials = true; return }
        let engine = engineForSync()
        status.isRunning = true
        status.lastError = nil
        defer {
            if passID == pass { status.isRunning = false; status.phase = nil }
        }
        let progress: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in
                guard let self, self.passID == pass, self.status.isRunning else { return }
                self.status.phase = message
            }
        }
        do {
            let report = try await engine.syncOnce(credentials, epicsProject: newTaskDefaults.projectKey, progress: progress)
            let newState = await engine.state
            guard passID == pass else { return }
            state = newState
            transitionCache = [:]
            status.lastRun = Date()
            status.lastReport = report
            status.isOffline = false
            NSLog("Foolscap Jira: synced, %d issues", report.fetched)
            if let why = report.epicsError { status.lastError = "The epics could not be fetched. \(why)" }
            if report.resolved > 0 { await library.rescan() }
        } catch JiraClientError.unauthorised {
            guard passID == pass else { return }
            status.isOffline = false
            status.lastError = "Jira rejected the email or API token."
            NSLog("Foolscap Jira: sync refused: unauthorised")
        } catch is CancellationError {
            // Stopped: nothing to report.
        } catch where JiraClientError.isOffline(error) {
            guard passID == pass else { return }
            status.isOffline = true
            NSLog("Foolscap Jira: sync offline: %@", String(describing: error))
        } catch {
            guard passID == pass else { return }
            status.isOffline = false
            status.lastError = "\(error)"
            NSLog("Foolscap Jira: sync failed: %@", String(describing: error))
        }
    }

    // MARK: Issues

    /// The sun button: the issue joins Today as a task in Tasks.md. ⌘Z takes the
    /// line out again if the sun wrote it, or sends it back to To do if it lifted one.
    public func pull(_ issue: JiraIssue) { pulling(issue) }

    /// The sun's work, as a task a caller can wait for: a new issue created straight into
    /// Today (`createTask(summary:today:)`) is pulled by this same code.
    @discardableResult
    private func pulling(_ issue: JiraIssue) -> Task<Void, Never> {
        guard let site = credentials?.site ?? URL(string: self.site) else { return Task {} }
        let engine = engineForSync()
        // Registered now, so an undo in flight sees it as the redo; what to reverse is known once the write lands.
        let outcome = PullOutcome()
        TaskUndo.manager?.registerUndo(withTarget: self) { section in
            switch outcome.value {
            case .written: section.unpull(issue)
            case .lifted: section.park(issue)
            case .unchanged, nil: break
            }
        }
        TaskUndo.manager?.setActionName("Pull \(issue.key) into Today")
        return Task { [weak self] in
            outcome.value = await engine.pull(issue, site: site)
            guard let self else { return }
            self.state = await engine.state
            await self.library.rescan()
        }
    }

    /// The sun again on a pulled issue: its task leaves Today for To do, as the
    /// moon on the daily page does. A third click, or ⌘Z, pulls it back.
    public func park(_ issue: JiraIssue) {
        let engine = engineForSync()
        TaskUndo.manager?.registerUndo(withTarget: self) { $0.pull(issue) }
        TaskUndo.manager?.setActionName("Send \(issue.key) back to To do")
        Task { [weak self] in
            guard await engine.park(issue), let self else { return }
            await self.library.rescan()
        }
    }

    /// Undoing a sun that wrote the task line: the line and the ledger entry go.
    private func unpull(_ issue: JiraIssue) {
        let engine = engineForSync()
        TaskUndo.manager?.registerUndo(withTarget: self) { $0.pull(issue) }
        Task { [weak self] in
            _ = await engine.unpull(issue)
            guard let self else { return }
            self.state = await engine.state
            await self.library.rescan()
        }
    }

    /// What a sun click did, filled in once its write has landed.
    private final class PullOutcome: @unchecked Sendable { var value: JiraTaskAdd? }

    /// Whether the issue's task is in Today now: pulled, not closed by Jira, and
    /// still marked `[/]` (by content key, else by a title starting "KEY ").
    public func isPulled(_ issue: JiraIssue) -> Bool {
        guard let pulled = state.ledger[issue.key], pulled.resolvedAt == nil else { return false }
        let prefix = issue.key + " "
        return todayTitles.contains { TaskItem.contentKey(for: $0) == pulled.contentKey || $0.hasPrefix(prefix) }
    }

    private func watchToday() {
        todayWatcher?.cancel()
        todayWatcher = Task { [weak self] in
            guard let self else { return }
            await self.reloadToday()
            for await _ in self.library.changes {
                guard !Task.isCancelled else { return }
                await self.reloadToday()
            }
        }
    }

    /// Re-read which tasks are in Today (done for every library change while started).
    public func reloadToday() async {
        let index = library.index
        todayTitles = await Task.detached(priority: .utility) {
            ((try? index.tasks()) ?? []).filter { $0.status == .today }.map(\.title)
        }.value
    }

    // MARK: Writes

    /// Fetch the issue's transitions once per pass, for the status menu.
    public func prefetchTransitions(for issue: JiraIssue) {
        guard let credentials, transitionCache[issue.key] == nil, !transitionFetches.contains(issue.key) else { return }
        transitionFetches.insert(issue.key)
        let client = self.client
        Task { [weak self] in
            let list = try? await client.transitions(for: issue.key, credentials)
            guard let self else { return }
            self.transitionFetches.remove(issue.key)
            if let list { self.transitionCache[issue.key] = list }
        }
    }

    /// One write at a time per issue, its outcome in the status line.
    @discardableResult
    private func write(key: String?, phase: String, _ work: @escaping @Sendable (JiraSyncEngine, JiraCredentials) async throws -> Void)
        -> Task<Bool, Never> {
        guard let credentials else { status.needsCredentials = true; return Task { false } }
        if let key { busyKeys.insert(key) }
        let engine = engineForSync()
        status.lastError = nil
        status.phase = phase
        return Task { [weak self] in
            var ok = false
            do {
                try await work(engine, credentials)
                ok = true
            } catch let error as JiraClientError {
                self?.status.lastError = error.message
            } catch where JiraClientError.isOffline(error) {
                self?.status.isOffline = true
            } catch {
                self?.status.lastError = "\(error)"
            }
            guard let self else { return ok }
            self.state = await engine.state
            if let key { self.busyKeys.remove(key); self.transitionCache[key] = nil }
            if self.status.phase == phase { self.status.phase = nil }
            return ok
        }
    }

    @discardableResult
    public func setStatus(_ issue: JiraIssue, to transition: JiraTransition) -> Task<Bool, Never> {
        let task = write(key: issue.key, phase: "Moving \(issue.key) to \(transition.toStatusName)…") { engine, credentials in
            try await engine.setStatus(issue, to: transition, credentials)
        }
        if transition.toCategory == .done, isPulled(issue) {
            Task { [weak self] in if await task.value { await self?.library.rescan() } }
        }
        return task
    }

    /// The + field: a Task in Jira. With `today` (⌘Return or the field's sun) the new issue is
    /// then pulled into Today as its row's sun would pull it, the same ledger entry and undo;
    /// its Jira status is left alone. The task ends once that write has landed, and
    /// `isCreating` holds until then, so the field stays shut until its text is cleared.
    @discardableResult
    public func createTask(summary: String, today: Bool = false) -> Task<Bool, Never> {
        isCreating = true
        let defaults = newTaskDefaults
        // The issue as the engine returned it: a sync in flight may replace `state.issues` meanwhile.
        let made = Created()
        let creation = write(key: nil, phase: "Creating the task…") { engine, credentials in
            made.issue = try await engine.create(summary: summary, defaults: defaults, credentials)
        }
        return Task { [weak self] in
            let ok = await creation.value
            if ok, today, let issue = made.issue { _ = await self?.pulling(issue).value }
            self?.isCreating = false
            return ok
        }
    }

    /// The issue a create made, handed out of the write's closure.
    private final class Created: @unchecked Sendable { var issue: JiraIssue? }

    @discardableResult
    public func comment(_ issue: JiraIssue, body: String) -> Task<Bool, Never> {
        write(key: issue.key, phase: "Posting a comment on \(issue.key)…") { engine, credentials in
            try await engine.comment(issue, body: body, credentials)
        }
    }

    public func open(_ issue: JiraIssue) {
        guard let site = credentials?.site ?? URL(string: self.site) else { return }
        Platform.openURL(issue.url(site: site))
    }

    /// How the page's "Open Settings…" reaches the Jira settings: the Mac opens its
    /// Settings window on the Jira tab, the phone turns to its Settings tab.
    nonisolated(unsafe) public static var openSettings: (@MainActor () -> Void)?

    public struct Group: Identifiable, Equatable {
        public var name: String
        /// Jira's "in progress" category: the group the page highlights.
        public var isActive: Bool
        public var issues: [JiraIssue]
        public var id: String { name }
    }

    /// Issues by Jira status, "In Progress" first, then the rest in the order
    /// Jira listed them; epics are containers, not work, and are left
    /// out. Within a group, priority first, then the latest change.
    /// What `--jira-sample` shows: one group per status, the first in progress.
    static let sampleIssues: [JiraIssue] = [
        JiraIssue(key: "FOOL-101", summary: "Rotate the service principal secret", statusName: "In Progress", statusCategory: .indeterminate, issueType: "Task", priority: "High", parentKey: "FOOL-2", parentSummary: "Platform", commentCount: 2),
        JiraIssue(key: "FOOL-98", summary: "Costing and MOU for the storage service", statusName: "In Progress", statusCategory: .indeterminate, issueType: "Task", priority: "Medium", parentKey: "FOOL-3", parentSummary: "BAU"),
        JiraIssue(key: "FOOL-120", summary: "Automate re-downloading models after a reimage", statusName: "Open", statusCategory: .new, issueType: "Task", priority: "Medium", parentKey: "FOOL-3", parentSummary: "BAU"),
        JiraIssue(key: "FOOL-119", summary: "Document how to reserve a pair of nodes", statusName: "Open", statusCategory: .new, issueType: "Task", priority: "Low", parentKey: "FOOL-3", parentSummary: "BAU", commentCount: 1),
        JiraIssue(key: "FOOL-77", summary: "Prepare the new network switches", statusName: "Awaiting - Internal", statusCategory: .indeterminate, issueType: "Task", priority: "Medium", parentKey: "FOOL-4", parentSummary: "Network", commentCount: 6),
        JiraIssue(key: "FOOL-35", summary: "Upgrade the monitoring stack", statusName: "To Do", statusCategory: .new, issueType: "Task", priority: "Low", parentKey: "FOOL-3", parentSummary: "BAU"),
    ]

    static let sampleEpics: [JiraIssue] = [
        JiraIssue(key: "FOOL-2", summary: "Platform", statusName: "In Progress", statusCategory: .indeterminate, issueType: "Epic", isEpic: true),
        JiraIssue(key: "FOOL-3", summary: "BAU", statusName: "In Progress", statusCategory: .indeterminate, issueType: "Epic", isEpic: true),
        JiraIssue(key: "FOOL-4", summary: "Network", statusName: "Open", statusCategory: .new, issueType: "Epic", isEpic: true),
    ]

    public var groups: [Group] {
        var order: [String] = []
        var byStatus: [String: [JiraIssue]] = [:]
        var active: Set<String> = []
        for issue in state.issues where !issue.isEpic {
            if byStatus[issue.statusName] == nil { order.append(issue.statusName) }
            byStatus[issue.statusName, default: []].append(issue)
            // Jira files waiting statuses ("Awaiting - Internal") under the in-progress
            // category too; only a status that says it is in progress gets the highlight.
            if issue.statusCategory == .indeterminate, issue.statusName.localizedCaseInsensitiveContains("progress") {
                active.insert(issue.statusName)
            }
        }
        let sorted = order.sorted { a, b in
            let aa = active.contains(a), ba = active.contains(b)
            return aa != ba ? aa : order.firstIndex(of: a)! < order.firstIndex(of: b)!
        }
        return sorted.map { name in
            let issues = byStatus[name]!.sorted { a, b in
                a.priorityRank != b.priorityRank ? a.priorityRank < b.priorityRank
                    : (a.updated ?? .distantPast) > (b.updated ?? .distantPast)
            }
            return Group(name: name, isActive: active.contains(name), issues: issues)
        }
    }

    public var openCount: Int { state.issues.filter { !$0.isEpic }.count }

    // MARK: NotebookSection

    /// An issue to scroll to and flash once the page shows it (a route from a
    /// `#jira` task elsewhere); the page clears it after the flash.
    public var pendingKey: String?

    /// A route's path is a bare issue key: the section owns no files.
    public func navigate(to route: SectionRoute) {
        guard let key = TaskLineParser.issueKey(in: route.path), key == route.path else { return }
        pendingKey = key
    }

    public func makeRootView() -> AnyView { AnyView(JiraPage(section: self)) }
    public func makeSettingsPane() -> AnyView? { AnyView(JiraSettingsPane(section: self)) }
}
