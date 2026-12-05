import AppIntents
import FoolscapCore
import FoolscapStore

/// "Add a Task to Foolscap": the phone's quick task, the twin of the Mac's hot-key panel.
/// It runs in the app's own process (Shortcuts launches the app in the background when
/// it is not running; a widget would need an App Group the free team lacks), so Siri, the
/// Action button, Back Tap, a Control Center shortcut or the Lock Screen can jot a task
/// into Tasks.md without opening Foolscap. `#tags` and `!!` priority are taken as typed.
struct AddTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add a Task"
    static let description = IntentDescription("Adds a task to Foolscap's Tasks tab. #tags and !! for priority are welcome.")
    static let openAppWhenRun = false

    @Parameter(title: "Task", requestValueDialog: "What is the task?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to Foolscap")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let added = try await QuickTask.file(text, status: .notStarted)
        return .result(dialog: "Added to Foolscap: \(added)")
    }
}

/// "Add a Task for Today": the same, with the task put straight into Today, so it shows in
/// the Today panel on the day's page (the Mac's ⌘Return in the quick-task panel).
struct AddTodayTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add a Task for Today"
    static let description = IntentDescription("Adds a task to Foolscap and puts it in Today, so it shows on today's page. #tags and !! for priority are welcome.")
    static let openAppWhenRun = false

    @Parameter(title: "Task", requestValueDialog: "What is the task for today?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to Today in Foolscap")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let added = try await QuickTask.file(text, status: .today)
        return .result(dialog: "Added to Today in Foolscap: \(added)")
    }
}

/// What both intents do: the line goes into Tasks.md under `status`.
@MainActor
enum QuickTask {
    /// Returns the task as it was written (trimmed); throws when there is nothing to write.
    static func file(_ text: String, status: TaskStatus) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AddTaskError.empty }
        let library: NotebookLibrary
        if let open = PhoneModel.current?.library {
            // The app is up (in front or in the background): its own library writes, so the
            // page and the index see the line at once.
            library = open
        } else {
            // The app's own copy stands in until a folder is chosen, as it does for the app.
            let root = BookmarkedFolder.resolve() ?? NotesFolder.defaultRoot
            library = try NotebookLibrary(folder: NotesFolder(root: root))
        }
        guard await library.addStandaloneTask(trimmed, status: status) else { throw AddTaskError.empty }
        return trimmed
    }
}

enum AddTaskError: Error, CustomLocalizedStringResourceConvertible {
    case empty
    var localizedStringResource: LocalizedStringResource { "The task is empty." }
}

/// The phrases Siri and the Shortcuts app offer for the two.
struct FoolscapShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AddTaskIntent(),
                    phrases: ["Add a task to \(.applicationName)", "Add \(.applicationName) task", "New task in \(.applicationName)"],
                    shortTitle: "Add a Task",
                    systemImageName: "checklist")
        AppShortcut(intent: AddTodayTaskIntent(),
                    phrases: ["Add a task for today to \(.applicationName)", "Add \(.applicationName) task for today",
                              "New task for today in \(.applicationName)"],
                    shortTitle: "Add a Task for Today",
                    systemImageName: "sun.max")
    }
}
