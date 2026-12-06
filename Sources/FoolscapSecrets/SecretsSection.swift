import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import FoolscapCore
import FoolscapStore
import FoolscapEditor

/// The Secrets tab: an encrypted address book of passwords, keys and codes,
/// filed A–Z, unlocked with Touch ID and locked again when idle.
@MainActor
@Observable
public final class SecretsSection: NotebookSection {
    public static let sectionID = "secrets"
    public static let enabledKey = "secretsEnabled"
    public static let lockMinutesKey = "secretsLockMinutes"
    public static let lockOnLeaveKey = "secretsLockOnLeave"
    /// Turning to the tab while locked asks for Touch ID at once (default on; `-secretsAutoUnlock NO`
    /// in the argument domain keeps a screenshot launch quiet).
    public static let autoUnlockKey = "secretsAutoUnlock"
    /// "Not now" on the page's offer to enrol this device: the offer stays away until Settings enrols it.
    public static let enrolDeclinedKey = "secretsEnrolDeclined"
    public static let defaultLockMinutes = 5
    public static let vaultFileName = "vault.foolscap-secrets"
    /// The draft being edited is a marker, not an entry id.
    public static let newEntryID = "new"

    public let id = SecretsSection.sectionID
    /// The sixth tab colour (pewter) is its own.
    public let tab = TabAppearance(label: "Secrets", systemImage: "lock.fill", colorIndex: 5, shortcut: "y")

    public let library: NotebookLibrary
    public let vault: SecretsVault
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let autoLock: AutoLock
    @ObservationIgnored private var copiedReset: Task<Void, Never>?
    /// The Touch ID prompt scheduled by `didEnterTab`, cancelled on leaving.
    @ObservationIgnored private var autoPrompt: Task<Void, Never>?

    // Page state (in memory only; nothing here is written anywhere).
    public var selectedLetter: SecretLetter = .letter("A")
    public var searchText = ""
    /// Tag chips in the strip that are on: an entry must carry every one of them.
    public var selectedTags: [String] = []
    /// A letter clicked after a tag was chosen narrows the tag's entries to that letter;
    /// choosing a tag shows them across every letter again.
    public private(set) var letterPinned = false
    /// The "All" chip: every entry across every letter under letter dividers, until a
    /// letter or a tag is chosen.
    public private(set) var showingAll = false
    public private(set) var editingID: String?
    /// The card being edited as a form (the usual way); nil while editing as text (`draft`).
    public var form: SecretForm?
    /// The form as it was opened, so Done on an untouched card rewrites nothing.
    @ObservationIgnored private var formOriginal: SecretForm?
    /// The card being edited as markdown text, after "Edit as Text".
    public private(set) var draft: NoteDocument?
    /// Titles folded to their one-line row.
    public var collapsed: Set<String> = []
    /// Field and block keys shown in the clear (`"<entry id>/<label>"`, `"<entry id>/block/<n>"`).
    public var revealed: Set<String> = []
    public private(set) var copiedKey: String?
    public private(set) var lockedAt: Date?
    /// Bumped when the lock deadline moves, so the countdown re-reads it.
    public private(set) var unlockGeneration = 0
    /// The page's offer to enrol this device was declined ("Not now"), kept in the defaults.
    public private(set) var enrolDeclined: Bool
    /// What the page's Enrol button reported (an error; nil after success).
    public private(set) var enrolMessage: String?

    public static func defaultVault(for library: NotebookLibrary) -> SecretsVault {
        let support = AppSupport.directory.appendingPathComponent("Secrets", isDirectory: true)
        var stores: [any DeviceKeyStore] = []
        if EnclaveKeyStore.isAvailable { stores.append(EnclaveKeyStore(blobURL: support.appendingPathComponent("enclave-key.bin"))) }
        stores.append(KeychainKeyStore())
        return SecretsVault(url: library.folder.secretsDirectory.appendingPathComponent(vaultFileName), deviceStores: stores)
    }

    public init(library: NotebookLibrary, vault: SecretsVault? = nil, defaults: UserDefaults = .standard) {
        self.library = library
        self.vault = vault ?? Self.defaultVault(for: library)
        self.defaults = defaults
        let minutes = defaults.object(forKey: Self.lockMinutesKey) == nil ? Self.defaultLockMinutes : defaults.integer(forKey: Self.lockMinutesKey)
        autoLock = AutoLock(lockAfter: TimeInterval(max(1, minutes)) * 60)
        enrolDeclined = defaults.bool(forKey: Self.enrolDeclinedKey)
        autoLock.onLock = { [weak self] in self?.lockNow() }
    }

    // MARK: Settings

    public var lockMinutes: Int {
        defaults.object(forKey: Self.lockMinutesKey) == nil ? Self.defaultLockMinutes : max(1, defaults.integer(forKey: Self.lockMinutesKey))
    }
    public var lockOnLeave: Bool { defaults.bool(forKey: Self.lockOnLeaveKey) }
    public var autoUnlock: Bool { defaults.object(forKey: Self.autoUnlockKey) == nil ? true : defaults.bool(forKey: Self.autoUnlockKey) }

    /// Called by the settings pane after the slider moves: the deadline follows at once.
    public func settingsChanged() {
        autoLock.lockAfter = TimeInterval(lockMinutes) * 60
        unlockGeneration += 1
    }

    // MARK: Lifecycle

    public func start() {
        vault.load()
        lockedAt = nil
    }

    public func stop() {
        autoPrompt?.cancel()
        lockNow()
        autoLock.stop()
    }

    public var isUnlocked: Bool { vault.state == .unlocked }
    /// When the vault locks if nothing happens; nil while locked.
    public var locksAt: Date? { autoLock.locksAt }

    /// Save, forget the key, show the padlock. Also the quit path (`AppModel.flush`).
    public func lockNow() {
        guard vault.state == .unlocked || vault.state == .unlocking else { return }
        if editingID != nil { commitEdit() }
        vault.lock()
        autoLock.stop()
        editingID = nil
        draft = nil
        form = nil
        revealed = []
        copiedKey = nil
        ConcealedPasteboard.clearIfOurs()
        lockedAt = Date()
    }

    /// `applicationDidResignActive`: write pending edits without locking.
    public func saveIfDirty() { vault.saveNow() }

    /// The phone's page reports taps and drags: the Mac's auto-lock sees every event itself.
    public func noteActivity() { autoLock.noteActivity() }

    /// The tab was turned away from; locks only when the setting asks for it.
    public func didLeaveTab() {
        autoPrompt?.cancel()
        autoPrompt = nil
        if lockOnLeave { lockNow() }
    }

    /// The tab was turned to (or the app opened on it): a locked vault with a device key
    /// asks for Touch ID by itself, like a locked note in Apple Notes, once the page turn
    /// (or the cover opening) has finished. A cancelled prompt leaves the padlock and
    /// its button until the tab is entered again; nothing re-asks on its own.
    public func didEnterTab(after delay: Duration = .milliseconds(700)) {
        autoPrompt?.cancel()
        guard autoUnlock, vault.state == .locked, vault.hasDeviceWrap else { return }
        autoPrompt = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.vault.state == .locked else { return }
            await self.unlockWithDevice()
        }
    }

    public func unlockWithDevice() async {
        await vault.unlockWithDevice()
        if vault.state == .unlocked { didUnlock() }
    }

    /// The passphrase unlock. `setUpDevice` is the locked page's "Use Face ID from now on"
    /// box, shown where this device has no key for the vault: ticked, the vault is wrapped for
    /// this device as it opens (no prompt: making the key needs none), so the next unlock is
    /// Face ID or Touch ID; unticked, the offer above the cards stays away.
    public func unlock(passphrase: String, setUpDevice: Bool? = nil) async {
        await vault.unlock(passphrase: passphrase)
        guard vault.state == .unlocked else { return }
        didUnlock()
        if let setUpDevice, vault.canEnrolDevice, !vault.hasDeviceWrap {
            if setUpDevice { enrolThisDevice() } else { declineEnrolment() }
        }
    }

    public func createVault(passphrase: String) throws {
        try vault.create(passphrase: passphrase)
        didUnlock()
    }

    // MARK: Enrolling this device

    /// The vault is open on a device that has no key for it (a phone, or a second Mac, after
    /// a passphrase unlock): the page offers Face ID or Touch ID for next time, until it is
    /// taken up here or in Settings, or declined.
    public var offersEnrolment: Bool {
        isUnlocked && vault.canEnrolDevice && !vault.hasDeviceWrap && !enrolDeclined
    }

    /// Enrol this device from the page's offer (Settings ▸ Secrets has the same button).
    public func enrolThisDevice() {
        do {
            try vault.enrolDevice()
            enrolMessage = nil
            setEnrolDeclined(false)
        } catch {
            enrolMessage = "Could not set it up: \(error.localizedDescription)"
        }
    }

    public func declineEnrolment() { setEnrolDeclined(true) }

    private func setEnrolDeclined(_ declined: Bool) {
        enrolDeclined = declined
        defaults.set(declined, forKey: Self.enrolDeclinedKey)
    }

    private func didUnlock() {
        autoLock.lockAfter = TimeInterval(lockMinutes) * 60
        autoLock.start()
        unlockGeneration += 1
        lockedAt = nil
        // `--secrets-sample` fills an empty (scratch) vault with made-up entries for screenshots.
        if CommandLine.arguments.contains("--secrets-sample"), vault.document?.entries.isEmpty == true {
            let today = Date()
            vault.edit { doc in
                for text in Self.sampleEntries { if let id = doc.insert(text) { doc.stamp(id: id, changed: today) } }
            }
        }
        if let doc = vault.document, !doc.lettersWithEntries.contains(selectedLetter), let first = doc.lettersWithEntries.min() {
            selectedLetter = first
        }
        // `--secrets-edit=Title` opens that card's form (`=new` a new card), for screenshots.
        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--secrets-edit=") }) {
            let title = String(arg.dropFirst("--secrets-edit=".count))
            if title == "new" {
                beginAdd()
            } else if let entry = vault.document?.entries.first(where: { $0.title == title }) {
                selectedLetter = entry.letter
                beginEdit(entry)
            }
        }
    }

    static let sampleEntries: [String] = [
        "## GitHub #work #dev\n- user: smat924\n- password: `Tr0ub4dor&3-staple`\n- site: https://github.com\nWork org account; SSO through Okta.\n",
        "## Google (personal) #personal\n- user: sean@example.com\n- password: `correct-horse-battery`\n- site: https://accounts.google.com\nBackup email is the uni one.\n",
        "## Gym locker\n- combination: `14-22-38`\n- locker: 14\n",
        "## GPG signing key #dev\n- key id: 0x7A3F 9C2E 1B44 D081\n```asc\n-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQdGBGXkQ2sBEADK8f1x9m2o4u7w0y3z5a6b8c1d2e4f6g8h0i2j4k6l8m0n2o4p6q\n-----END PGP PRIVATE KEY BLOCK-----\n```\nExpires 2027-04.\n",
        "## Apple ID #personal\n- user: sean@example.com\n- password: `pear-tree-2026`\n- site: https://appleid.apple.com\n",
        "## Bank #personal\n- account: 12-3456-7890123-00\n- pin: `4321`\n- site: https://online.example.bank\n",
        "## Wi-Fi at home\n- ssid: Matheny-5G\n- password: `teapot-lemon-42`\n",
        "## Zoom #work\n- user: sean@example.com\n- password: `meeting-room-9`\n- site: https://zoom.us\n",
        "## 1Password emergency kit\n- secret key: `A3-XXXXXX-XXXXXX-XXXXX-XXXXX-XXXXX-XXXXX`\nPrinted copy in the desk drawer.\n",
    ]

    // MARK: What the page shows

    public var document: SecretsDocument? { vault.document }
    public var entryCount: Int { document?.entries.count ?? 0 }
    public var lettersWithEntries: Set<SecretLetter> { document?.lettersWithEntries ?? [] }
    public var knownTags: [String] { document?.tags ?? [] }
    public var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The strip's chips: the vault's tags, most used first, plus any chosen tag that
    /// has since lost its last entry (so it can still be switched off).
    public var stripTags: [String] {
        var tags = knownTags
        for chosen in selectedTags where !tags.contains(chosen) { tags.append(chosen) }
        return tags
    }

    public func toggleTag(_ tag: String) {
        if let i = selectedTags.firstIndex(of: tag) { selectedTags.remove(at: i) } else { selectedTags.append(tag) }
        letterPinned = false
        showingAll = false
    }

    /// The "All" chip: no tag filter, and every letter's entries listed at once.
    public func showAll() {
        selectedTags = []
        letterPinned = false
        showingAll = true
    }

    /// Search hits, tagged entries and "All" are listed across the letters, under letter dividers.
    public var showsAllLetters: Bool { isSearching || showingAll || (!selectedTags.isEmpty && !letterPinned) }

    private func passesTags(_ entry: SecretEntry) -> Bool { selectedTags.allSatisfy { entry.tags.contains($0) } }

    /// Letters with something to show under the search and tag filters (every letter
    /// with entries when neither is on).
    public var lettersWithMatches: Set<SecretLetter> {
        guard let document else { return [] }
        let pool = isSearching ? document.matching(searchText) : document.entries
        return Set(pool.filter(passesTags).map(\.letter))
    }

    public struct LetterEntries: Identifiable {
        public var letter: SecretLetter
        public var entries: [SecretEntry]
        public var id: SecretLetter { letter }
    }

    /// The cards to show: search hits grouped by letter, or the given letters' entries.
    public func entriesToShow(for letters: [SecretLetter]) -> [LetterEntries] {
        guard let document else { return [] }
        if showsAllLetters {
            let hits = (isSearching ? document.matching(searchText) : document.entries).filter(passesTags)
            return SecretLetter.all.compactMap { letter in
                let under = hits.filter { $0.letter == letter }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                return under.isEmpty ? nil : LetterEntries(letter: letter, entries: under)
            }
        }
        return letters.map { LetterEntries(letter: $0, entries: document.entries(under: $0).filter(passesTags)) }
    }

    public func select(_ letter: SecretLetter) {
        selectedLetter = letter
        searchText = ""
        letterPinned = true
        showingAll = false
    }

    // MARK: Edits

    public var isEditing: Bool { editingID != nil }

    /// A new card at the top of the current letter, open as a form.
    public func beginAdd() {
        guard isUnlocked else { return }
        if editingID != nil { commitEdit() }
        startForm(.blank())
        editingID = Self.newEntryID
    }

    public func beginEdit(_ entry: SecretEntry) {
        guard isUnlocked else { return }
        if editingID != nil { commitEdit() }
        startForm(SecretForm(entry: entry))
        editingID = entry.id
    }

    private func startForm(_ value: SecretForm) {
        draft = nil
        form = value
        formOriginal = value
    }

    /// The form's entry as markdown in the text editor (for pasting a list of entries,
    /// or for anything the form does not show).
    public func editAsText() {
        guard let form else { return }
        let untouched = formOriginal.map(form.sameContent(as:)) ?? false
        let text: String
        if editingID == Self.newEntryID, untouched {
            text = SecretsDocument.template
        } else if untouched, let id = editingID, let entry = document?.entries.first(where: { $0.id == id }) {
            text = entry.raw
        } else {
            text = form.markdown(keepingEmpty: true)
        }
        draft = makeDraft(text)
        self.form = nil
    }

    /// The text holds one entry at most, so it can go back into the form.
    public var canEditAsForm: Bool {
        guard let draft else { return false }
        return SecretsDocument.pieces(of: draft.text).count <= 1
    }

    /// Back from the text editor to the form, with what was typed.
    public func editAsForm() {
        guard let draft, canEditAsForm else { return }
        let normalised = SecretsDocument.normalised(draft.text)
        let parsed = normalised.isEmpty ? SecretForm(fields: SecretForm.blank().fields) : SecretForm(entry: SecretEntry(raw: normalised, ordinal: 0))
        self.draft = nil
        form = parsed
        // Done compares against the card as it was opened, not as it came back from the text.
        if editingID == Self.newEntryID { formOriginal = .blank() }
    }

    private func makeDraft(_ text: String) -> NoteDocument {
        // A path and URL the editor needs for its own bookkeeping; this document never
        // enters the library and the editor's attachments, link cards and fold memory are off.
        let doc = NoteDocument(path: "Secrets/draft.md", url: AppSupport.directory.appendingPathComponent("Secrets/draft-never-written.md"), day: nil)
        doc.setText(text)
        return doc
    }

    /// Done: the form or the draft's text goes into the vault (an empty title in the text
    /// drops the entry; a form with no title changes nothing).
    public func commitEdit() {
        if let form, let editingID {
            commitForm(form, editingID: editingID)
            return
        }
        guard let editingID, let draft else { return }
        let text = editingID == Self.newEntryID ? Self.withoutTemplateLeftovers(draft.text) : draft.text
        let today = Date()
        var landed: SecretLetter?
        vault.edit { doc in
            if editingID == Self.newEntryID {
                // A pasted list with several `## ` headings makes several entries.
                let ids = doc.insertAll(text).added
                // The stamps rewrite the entries (and so their ids): read the letter first.
                landed = ids.first.flatMap { id in doc.entries.first { $0.id == id }?.letter }
                for id in ids { doc.stamp(id: id, changed: today) }
            } else if let before = doc.entries.first(where: { $0.id == editingID }) {
                if SecretsDocument.normalised(text) != before.raw {
                    for id in doc.replace(id: editingID, with: text) { doc.stamp(id: id, changed: today) }
                }
            }
        }
        self.editingID = nil
        self.draft = nil
        if let landed, !isSearching { selectedLetter = landed }
    }

    /// A list pasted into the new card lands around the template's lines: the empty
    /// `- user:`, `- password:` and `- site:` would otherwise tail the last pasted entry.
    /// Only a text with several entries is cleaned; a single card keeps what was typed.
    public static func withoutTemplateLeftovers(_ text: String) -> String {
        guard SecretsDocument.pieces(of: text).count > 1 else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.firstMatch(of: /^- (?:user|site):\s*$|^- password:\s*``\s*$/) == nil }
            .joined(separator: "\n")
    }

    private func commitForm(_ form: SecretForm, editingID: String) {
        defer {
            self.editingID = nil
            self.form = nil
            formOriginal = nil
        }
        guard form.hasTitle, !(formOriginal.map(form.sameContent(as:)) ?? false) else { return }
        let today = Date()
        var landed: SecretLetter?
        vault.edit { doc in
            if editingID == Self.newEntryID {
                guard let id = doc.insert(form.markdown()) else { return }
                landed = doc.entries.first { $0.id == id }?.letter
                doc.stamp(id: id, changed: today)
            } else if doc.entries.contains(where: { $0.id == editingID }) {
                for id in doc.replace(id: editingID, with: form.markdown()) { doc.stamp(id: id, changed: today) }
            }
        }
        if let landed, !isSearching { selectedLetter = landed }
    }

    public func cancelEdit() {
        editingID = nil
        draft = nil
        form = nil
        formOriginal = nil
    }

    /// Add the entries of a markdown text in the vault's own format (`## Title #tags`,
    /// `- label: value`, a value in backticks secret). Entries without a `changed` line
    /// are stamped today; an entry already there byte for byte is skipped.
    public struct ImportResult: Equatable, Sendable { public var added: Int; public var skipped: Int }
    @discardableResult
    public func importMarkdown(_ text: String) -> ImportResult {
        guard isUnlocked else { return ImportResult(added: 0, skipped: 0) }
        if editingID != nil { commitEdit() }
        let today = Date()
        var result = ImportResult(added: 0, skipped: 0)
        vault.edit { doc in
            let (ids, skipped) = doc.insertAll(text)
            result = ImportResult(added: ids.count, skipped: skipped)
            for id in ids where doc.entries.first(where: { $0.id == id })?.changed == nil { doc.stamp(id: id, changed: today) }
        }
        return result
    }

    public func delete(_ entry: SecretEntry) {
        if editingID == entry.id { cancelEdit() }
        vault.edit { $0.remove(id: entry.id) }
    }

    public func removeTag(_ tag: String, from entry: SecretEntry) {
        vault.edit { $0.removeTag(tag, from: entry.id) }
    }

    public func toggleCollapsed(_ entry: SecretEntry) {
        if collapsed.contains(entry.title) { collapsed.remove(entry.title) } else { collapsed.insert(entry.title) }
    }

    public func toggleRevealed(_ key: String) {
        if revealed.contains(key) { revealed.remove(key) } else { revealed.insert(key) }
    }

    /// Copy a value; the tick beside it shows for a moment, the clipboard clears later.
    public func copy(_ value: String, key: String) {
        ConcealedPasteboard.copy(value)
        copiedKey = key
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            if self?.copiedKey == key { self?.copiedKey = nil }
        }
    }

    // MARK: Section

    public func makeRootView() -> AnyView { AnyView(SecretsPage(section: self)) }
    public func makeSettingsPane() -> AnyView? { AnyView(SecretsSettingsPane(section: self)) }
}

public extension SecretsDocument {
    /// Take a `#tag` off an entry's heading or list lines (a tag-only list line goes).
    mutating func removeTag(_ tag: String, from id: String) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        // The tag goes with the space before it (so "One #work #dev" closes up to "One #dev").
        let escaped = NSRegularExpression.escapedPattern(for: tag)
        guard let pattern = try? Regex("(\\s#" + escaped + "|^#" + escaped + ")(?=\\s|$)") else { return }
        let lines = entry.raw.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            String(line).replacing(pattern, with: "").replacing(/\s+$/, with: "")
        }
        let kept = lines.filter { $0.firstMatch(of: /^\s*[-*]\s*$/) == nil }
        replace(id: id, with: kept.joined(separator: "\n"))
    }
}
