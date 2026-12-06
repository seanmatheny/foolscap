import SwiftUI
import FoolscapCore
import FoolscapStore
import FoolscapEditor
import FoolscapUI

/// The Secrets tab: the title row (padlock, countdown, search, New), the index
/// cards for the chosen letter, a faint letter watermark in the page's lower
/// corner on the spine side and the thumb index cut into the page beside the
/// big tabs.
struct SecretsPage: View {
    @Environment(\.notebookTheme) private var theme
    @Environment(\.notebookTabEdge) private var tabEdge
    @Environment(\.compactPage) private var compact
    /// The phone's tab chip sits at the top of the tab side, where the thumb index starts:
    /// the index starts below it (until 0.33.0 the chip covered a letter or two).
    @Environment(\.pageChipInset) private var chipRoom
    @Bindable var section: SecretsSection
    @FocusState private var searchFocused: Bool
    @State private var pageHeight: CGFloat = 710

    private var pitch: CGFloat { theme.linePitch }
    private var scale: CGFloat { theme.type.body.size / 15 }
    static let fieldGap: CGFloat = 3
    /// The New button as the empty page names it: a phone has no ⌘N.
    static let newHint = DeviceAuth.isPhone ? "New" : "New (⌘N)"

    var body: some View {
        let palette = EditorPalette(theme: theme)
        let layout = ThumbIndexLayout(pageHeight: pageHeight - chipRoom)
        let group = layout.group(containing: section.selectedLetter)
        let unlocked = section.isUnlocked
        let left = tabEdge == .left
        // On a phone the thumb index needs more than the narrow column leaves on its side.
        let indexRoom = ThumbIndexView.selectedWidth + 6
        let leading = compact && left ? max(PageRuling.textLeft, indexRoom) : PageRuling.textLeft
        let trailing = compact ? (left ? PageRuling.textRight : max(PageRuling.textRight, indexRoom)) : 44
        GeometryReader { geo in
            ZStack(alignment: left ? .topLeading : .topTrailing) {
                // The letter is printed on the page's foot, where the cards seldom
                // reach: under the title row the first card cut it in half.
                if unlocked, !section.showsAllLetters, let group {
                    Text(group.label)
                        .font(theme.type.heading.face(110 * scale, weight: .bold))
                        .foregroundStyle(theme.ink.color.opacity(0.06))
                        .padding(.bottom, pitch * 0.6)
                        .padding(.trailing, left ? 60 : 70)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .allowsHitTesting(false)
                }
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        RulingView(pitch: pitch, topInset: pitch + PageRuling.ruleOffset(palette), marginX: leading)
                            .frame(minHeight: geo.size.height)
                        VStack(alignment: .leading, spacing: 0) {
                            header
                            content(group: group)
                            Spacer(minLength: pitch * 2)
                        }
                        .padding(.leading, leading)
                        .padding(.trailing, trailing)
                        .padding(.top, pitch + PageRuling.rowShift(palette))
                    }
                }
                if unlocked {
                    ThumbIndexView(layout: layout, selected: group, active: section.lettersWithMatches) { picked in
                        section.select(picked.letters.first { section.lettersWithEntries.contains($0) } ?? picked.letters[0])
                    }
                    .padding(.top, chipRoom)
                }
            }
            .onAppear { pageHeight = geo.size.height }
            .onChange(of: geo.size.height) { _, h in pageHeight = h }
        }
        .foregroundStyle(theme.ink.color)
        .focusable()
        .reportsActivity(to: section)
        .focusEffectDisabled()
        .onKeyPress(characters: .alphanumerics.union(CharacterSet(charactersIn: "#")), phases: .down) { press in
            guard section.isUnlocked, !section.isEditing, !searchFocused, press.modifiers.isEmpty else { return .ignored }
            section.select(SecretLetter.filing(for: String(press.characters)))
            return .handled
        }
    }

    // MARK: Title row

    /// Title, padlock, status, search and New on one line; on a phone the status and
    /// the search field take the line under them.
    private var header: some View {
        let unlocked = section.isUnlocked
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Secrets").font(theme.type.heading.font).fontWeight(.bold)
                // The padlock is a switch: open, a click locks the vault; shut, it asks for Touch ID or Face ID.
                Button {
                    if unlocked { section.lockNow() } else if section.vault.hasDeviceWrap { Task { await section.unlockWithDevice() } }
                } label: {
                    Image(systemName: unlocked ? "lock.open.fill" : "lock.fill")
                        .font(.system(size: 13 * scale, weight: .semibold))
                        .foregroundStyle(unlocked ? theme.accent.color : theme.dimInk.color)
                }
                .buttonStyle(.plain)
                .linkPointer()
                .help(unlocked ? "Lock (⌃⌘L)" : "Unlock with \(DeviceAuth.biometryName)")
                if !compact { statusText }
                Spacer()
                if unlocked {
                    if !compact { searchField }
                    newButton
                }
            }
            .clearOfTabChip()
            .frame(height: pitch * 1.5 - Self.fieldGap)
            if compact, unlocked {
                HStack(spacing: 8) {
                    searchField
                    statusText
                }
                .frame(height: pitch)
            }
        }
    }

    private var statusText: some View {
        status
            .font(theme.type.body.face(12.5 * scale))
            .foregroundStyle(theme.dimInk.color)
            .lineLimit(1)
    }

    private var newButton: some View {
        Button { section.beginAdd() } label: {
            Label("New", systemImage: "plus")
                .font(theme.type.body.face(12.5, weight: .semibold))
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Capsule().fill(theme.accent.color.opacity(0.16)))
                .overlay(Capsule().stroke(theme.accent.color.opacity(0.35), lineWidth: 0.5))
                .foregroundStyle(theme.accent.color)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("n", modifiers: [.command])
        .help("New secret (⌘N)")
    }

    @ViewBuilder private var status: some View {
        switch section.vault.state {
        case .unlocked:
            let count = section.entryCount
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let _ = section.unlockGeneration
                let entries = count == 1 ? "1 entry" : "\(count) entries"
                if let at = section.locksAt {
                    Text("\(entries) · locks in \(Self.countdown(until: at, now: context.date))")
                } else {
                    Text(entries)
                }
            }
        case .locked, .unlocking:
            if let at = section.lockedAt {
                Text("Locked at " + DateFormatter.localizedString(from: at, dateStyle: .none, timeStyle: .short))
            } else {
                Text("Locked")
            }
        case .failed:
            Text("Cannot be opened").foregroundStyle(.red)
        case .absent:
            Text("")
        }
    }

    static func countdown(until deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now).rounded(.down)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.dimInk.color)
            TextField("Search titles, fields, notes", text: $section.searchText)
                .font(theme.type.body.face(13 * scale))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .completesTags(in: $section.searchText, known: section.knownTags)
            if !section.searchText.isEmpty {
                Button { section.searchText = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                    .buttonStyle(.plain).foregroundStyle(theme.dimInk.color)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .frame(width: compact ? nil : 230)
        .frame(maxWidth: compact ? .infinity : nil)
        .background(RoundedRectangle(cornerRadius: 6).fill(theme.ink.color.opacity(searchFocused ? 0.07 : 0.04)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.ink.color.opacity(searchFocused ? 0.22 : 0.12), lineWidth: 0.5))
        .colorScheme(theme.isDark ? .dark : .light)
    }

    // MARK: Below the title

    @ViewBuilder private func content(group: LetterGroup?) -> some View {
        switch section.vault.state {
        case .absent:
            SetupView(section: section)
        case .locked, .unlocking, .failed:
            LockedView(section: section)
        case .unlocked:
            if section.offersEnrolment { enrolOffer }
            tagStrip.frame(height: pitch)
            cards(letters: group?.letters ?? [section.selectedLetter])
        }
    }

    /// Opened with the passphrase on a device that has no key for the vault (a phone, a
    /// second Mac): offer Face ID or Touch ID for next time, here rather than in Settings.
    private var enrolOffer: some View {
        let buttons = HStack(spacing: 12) {
            Button("Turn On") { section.enrolThisDevice() }.foregroundStyle(theme.accent.color)
            Button("Not now") { section.declineEnrolment() }.foregroundStyle(theme.dimInk.color)
        }
        .font(theme.type.body.face(12.5 * scale, weight: .semibold))
        .buttonStyle(.plain)
        let line = HStack(spacing: 8) {
            Image(systemName: DeviceAuth.biometrySymbol)
            Text("Unlock with \(DeviceAuth.biometryName) from now on?")
        }
        return VStack(alignment: .leading, spacing: 4) {
            // One row where it fits (a window), the buttons under the question on a phone.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { line; buttons }
                VStack(alignment: .leading, spacing: 6) { line; buttons }
            }
            .font(theme.type.body.face(12.5 * scale))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 14).fill(theme.accent.color.opacity(0.14)))
            if let message = section.enrolMessage {
                Text(message).font(theme.type.body.face(12 * scale)).foregroundStyle(.red)
            }
        }
        .padding(.bottom, 6)
    }

    /// One-click tag filters, most used first, as on the Tasks tab.
    private var tagStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                FilterChip(label: "All", isOn: section.showingAll) { section.showAll() }
                ForEach(section.stripTags, id: \.self) { tag in
                    FilterChip(label: "#" + tag, isOn: section.selectedTags.contains(tag)) { section.toggleTag(tag) }
                }
            }
            .padding(.trailing, 4).padding(.vertical, 2)
        }
    }

    private func cards(letters: [SecretLetter]) -> some View {
        let shown = section.entriesToShow(for: letters)
        let showsHeadings = section.showsAllLetters || letters.count > 1
        let nothing = shown.allSatisfy { $0.entries.isEmpty } && section.editingID != SecretsSection.newEntryID
        return VStack(alignment: .leading, spacing: pitch * 0.75) {
            if section.editingID == SecretsSection.newEntryID { editor }
            ForEach(shown) { under in
                if showsHeadings, !under.entries.isEmpty {
                    Text(under.letter.description)
                        .font(theme.type.heading.face(15 * scale, weight: .bold))
                        .foregroundStyle(theme.dimInk.color)
                        .frame(height: pitch, alignment: .bottomLeading)
                }
                ForEach(under.entries) { entry in
                    if section.editingID == entry.id {
                        editor
                    } else {
                        SecretCardView(section: section, entry: entry)
                    }
                }
            }
            if nothing {
                Text(emptyMessage(letters: letters))
                    .font(theme.type.body.face(14 * scale)).italic()
                    .foregroundStyle(theme.dimInk.color)
                    .lineLimit(compact ? 3 : 1)
                    .fixedSize(horizontal: false, vertical: compact)
                    .frame(minHeight: pitch)
            }
        }
        .padding(.top, pitch / 2)
    }

    /// The card being edited: the form, or the markdown after "Edit as Text".
    @ViewBuilder private var editor: some View {
        if section.form != nil {
            SecretEntryForm(section: section)
        } else if let draft = section.draft {
            SecretEntryEditor(section: section, document: draft)
        }
    }

    private func emptyMessage(letters: [SecretLetter]) -> String {
        let tags = section.selectedTags.map { "#" + $0 }.joined(separator: " ")
        if section.isSearching {
            let q = section.searchText.trimmingCharacters(in: .whitespaces)
            return tags.isEmpty ? "Nothing matches “\(q)”." : "Nothing matches “\(q)” with \(tags)."
        }
        if section.showsAllLetters { return tags.isEmpty ? "Nothing in the vault yet. \(Self.newHint) adds a card." : "Nothing carries \(tags)." }
        let where_ = letters.map(\.description).joined(separator: ", ")
        return tags.isEmpty ? "Nothing filed under \(where_) yet. \(Self.newHint) adds a card here."
            : "Nothing under \(where_) carries \(tags); the brighter letters do, and \(tags) in the strip lists them all."
    }
}

private extension View {
    /// On the phone every tap and drag on the page keeps the vault open; the Mac's
    /// auto-lock watches the app's events itself.
    @ViewBuilder
    func reportsActivity(to section: SecretsSection) -> some View {
        #if canImport(AppKit)
        self
        #else
        simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in section.noteActivity() })
        #endif
    }
}
