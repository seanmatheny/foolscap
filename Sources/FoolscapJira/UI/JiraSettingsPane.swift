import SwiftUI
import FoolscapCore
import FoolscapStore
import FoolscapUI

extension JiraSection {
    /// One line for the page and the settings pane: error, offline, phase or last run.
    var statusText: String {
        if let error = status.lastError { return error }
        if status.isOffline && !status.isRunning {
            // The host is named: a site typed wrong looks exactly like no connection.
            let host = credentials?.site.host ?? URL(string: site)?.host ?? "Jira"
            return "Can't reach \(host); syncs when it can"
        }
        if let phase = status.phase { return phase }
        guard let run = status.lastRun ?? state.lastSync else { return credentials == nil ? "" : "Not synced yet" }
        var text = "Synced " + DateFormatter.localizedString(from: run, dateStyle: .short, timeStyle: .short)
        if let r = status.lastReport, r.resolved > 0 { text += " · \(r.resolved) closed in Jira, ticked" }
        return text
    }
}

/// The Jira group in Settings, under the master toggle.
struct JiraSettingsPane: View {
    @Environment(\.compactPage) private var compact
    @Bindable var section: JiraSection
    @AppStorage(JiraSection.minutesKey) private var syncMinutes = JiraSection.defaultSyncMinutes
    @AppStorage(JiraSection.projectKey) private var projectKey = JiraSection.defaultProject
    @AppStorage(JiraSection.epicKey) private var epicKey = JiraSection.defaultEpic
    @AppStorage(JiraSection.boardKey) private var boardID = JiraSection.defaultBoard
    @State private var site = ""
    @State private var email = ""
    @State private var token = ""
    @State private var saveError: String?

    var body: some View {
        TextField("Site", text: $site, prompt: Text("https://your-site.atlassian.net"))
            .typedAsAddress()
        TextField("Email", text: $email, prompt: Text("you@example.com"))
            .typedAsEmail()
        SecureField("API token", text: $token,
                    prompt: Text(section.credentials == nil ? "Paste a token; it goes into your Keychain" : "In your Keychain; paste to replace"))
        Text("Save puts the token in this device's Keychain and keeps no copy: not in Foolscap's settings, its files or its backups. Foolscap reads it from the Keychain each time it syncs.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Save") {
                do {
                    try section.saveCredentials(site: site, email: email, token: token)
                    token = ""
                    saveError = nil
                } catch JiraClientError.unauthorised {
                    saveError = "Paste an API token."
                } catch let error as KeychainError {
                    saveError = "The token could not be kept in the Keychain: \(error.message)"
                } catch {
                    saveError = "That does not look like a site address."
                }
            }
            .disabled(site.trimmingCharacters(in: .whitespaces).isEmpty || email.trimmingCharacters(in: .whitespaces).isEmpty
                      || (token.isEmpty && section.credentials == nil))
            Button("Forget") { section.clearCredentials(); token = "" }
                .disabled(section.credentials == nil)
            if section.credentials != nil { Text("Connected").foregroundStyle(.secondary) }
        }
        if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
        HStack(spacing: 4) {
            Link("Create an API token", destination: URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!)
            Text("at Atlassian (one made for Foolscap, so it can be revoked on its own).")
        }
        .font(.caption).foregroundStyle(.secondary)
        Picker("Check Jira", selection: $syncMinutes) {
            Text("Every 15 minutes").tag(15)
            Text("Every 30 minutes").tag(30)
            Text("Every hour").tag(60)
            Text("Every 3 hours").tag(180)
            Text("Every 6 hours").tag(360)
            Text("Only when I ask").tag(0)
        }
        .onChange(of: syncMinutes) { _, _ in section.settingsChanged() }
        LabeledContent("Sync") {
            HStack {
                Button(section.status.isRunning ? "Syncing…" : "Sync Now") { section.syncNow() }
                    .disabled(section.status.isRunning || section.credentials == nil)
                if !compact { Text(section.statusText).foregroundStyle(.secondary).lineLimit(2) }
            }
        }
        // A phone's row has no room beside the button: the outcome goes on a line of its own.
        if compact, !section.statusText.isEmpty {
            Text(section.statusText).font(.caption).foregroundStyle(section.status.lastError == nil ? Color.secondary : Color.red)
        }
        Text("The sun on an issue adds `- [/] KEY summary #jira` to Tasks.md with a link to the issue, so it sits under today's date; a second click, or the moon on the task, sends it back to To do. When Jira marks the issue Done, the next sync ticks the task. Ticking the task here does not change Jira; the status menu on the Jira tab does.")
            .font(.caption).foregroundStyle(.secondary)
        TextField("New tasks: project", text: $projectKey, prompt: Text("CPAS"))
        TextField("Epic", text: $epicKey, prompt: Text("CPAS-2, or blank for none"))
        TextField("Board", value: $boardID, format: .number, prompt: Text("1045, or 0 to skip the sprint"))
        Text("A task typed into the Jira tab's + field is a Task in this project, under this epic, assigned to you, in the board's open sprint. The epic chip in that field picks among the project's open epics and changes this one too. ⌘Return there, or the field's sun, makes the task and pulls it into Today in one go; its Jira status is left as it is.")
            .font(.caption).foregroundStyle(.secondary)
        .onAppear {
            site = section.site
            email = section.email
        }
    }
}

private extension View {
    /// A phone's keyboard for a web address: no capitals, no corrections.
    @ViewBuilder
    func typedAsAddress() -> some View {
        #if canImport(UIKit)
        keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }

    @ViewBuilder
    func typedAsEmail() -> some View {
        #if canImport(UIKit)
        keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }
}
