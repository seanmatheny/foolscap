import SwiftUI
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// The shelf: a header with the way back out of a folder, the order chips, the title
/// filter and the button that makes a folder, then the open folder's folders, its
/// notes' covers and, last, a card that starts a new note.
struct ReferenceShelf: View {
    @Environment(\.notebookTheme) private var theme
    @Environment(\.compactPage) private var compact
    @Bindable var section: ReferenceSection
    @FocusState private var filterFocused: Bool
    @State private var prompt: NamePrompt?
    @State private var promptText = ""
    @State private var promptError: String?
    @State private var trashing: ShelfThing?
    @State private var trashFailed: ShelfThing?
    @State private var picking: ReferenceNote?

    private var pitch: CGFloat { theme.linePitch }
    private var scale: CGFloat { theme.type.body.size / 15 }

    /// A name being asked for: a new note's or folder's, or a new one for either.
    enum NamePrompt: Identifiable, Equatable {
        case create
        case rename(ReferenceNote)
        case createFolder
        case renameFolder(ReferenceFolder)

        var id: String {
            switch self {
            case .create: return "create"
            case .rename(let note): return "rename:" + note.path
            case .createFolder: return "folder"
            case .renameFolder(let folder): return "rename-folder:" + folder.key
            }
        }

        var title: String {
            switch self {
            case .create: return "New Reference Note"
            case .rename(let note): return "Rename “\(note.title)”"
            case .createFolder: return "New Folder"
            case .renameFolder(let folder): return "Rename the Folder “\(folder.name)”"
            }
        }

        /// What the field holds as it opens.
        var initial: String {
            switch self {
            case .rename(let note): return note.title
            case .renameFolder(let folder): return folder.name
            case .create, .createFolder: return ""
            }
        }

        var isFolder: Bool {
            switch self {
            case .createFolder, .renameFolder: return true
            case .create, .rename: return false
            }
        }

        var action: String {
            switch self {
            case .create, .createFolder: return "Create"
            case .rename, .renameFolder: return "Rename"
            }
        }
    }

    /// A note or a folder on its way to the Trash.
    enum ShelfThing: Equatable {
        case note(ReferenceNote)
        case folder(ReferenceFolder)
    }

    var body: some View {
        GeometryReader { geo in
            let leading = PageColumn.textLeft, trailing = PageColumn.trailing(compact: compact)
            ScrollView {
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(minHeight: geo.size.height)
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        Spacer().frame(height: pitch / 2)
                        if let hint {
                            Text(hint)
                                .font(theme.type.body.face(14 * scale)).foregroundStyle(theme.dimInk.color)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, pitch)
                        }
                        if section.hasLoaded || !section.notes.isEmpty {
                            grid(width: max(120, geo.size.width - leading - trailing))
                        }
                        Spacer(minLength: pitch * 2)
                    }
                    .padding(.leading, leading)
                    .padding(.trailing, trailing)
                    .padding(.top, pitch)
                }
            }
        }
        // The ink goes on the shelf, inside the alert's anchor: an alert's text field takes
        // the foreground style it is attached under, and a light theme's ink is unreadable
        // in a dark system alert.
        .foregroundStyle(theme.ink.color)
        .alert(prompt?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField(prompt?.isFolder == true ? "Name" : "Title", text: $promptText)
            Button(prompt?.action ?? "OK") { commitPrompt() }
            Button("Cancel", role: .cancel) { prompt = nil }
        } message: {
            if let promptError { Text(promptError) }
        }
        .confirmationDialog(trashing.map(trashQuestion) ?? "",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }),
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                guard let thing = trashing else { return }
                Task {
                    do { try await remove(thing, permanently: false) } catch { trashFailed = thing }
                }
            }
        }
        .confirmationDialog(trashFailed.map(deleteQuestion) ?? "",
                            isPresented: Binding(get: { trashFailed != nil }, set: { if !$0 { trashFailed = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let thing = trashFailed else { return }
                Task {
                    do { try await remove(thing, permanently: true) }
                    catch { section.lastError = "Could not delete “\(name(of: thing))”: \(error.localizedDescription)" }
                }
            }
        } message: { Text("This cannot be undone.") }
        .sheet(item: compact ? $picking : .constant(nil)) { note in
            CoverPicker(section: section, note: note)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: "\(section.pendingCoverPicker ?? "")|\(section.notes.count)", initial: true) {
            guard let title = section.pendingCoverPicker, let note = section.notes.first(where: { $0.title == title }) else { return }
            section.pendingCoverPicker = nil
            picking = note
        }
    }

    /// A line under the header while there is nothing to show: what the shelf is for,
    /// or how a new folder gets its notes.
    private var hint: String? {
        guard section.hasLoaded, section.filter.isEmpty else { return nil }
        if section.openFolder == nil {
            return section.notes.isEmpty
                ? "Notes you come back to (a packing list, the boiler's manual, how the backups work) live here, each with a cover of its own."
                : nil
        }
        guard section.shelf.isEmpty, section.shelfFolders.isEmpty else { return nil }
        return compact ? "Nothing in this folder yet. Start a note here, or file one with Move to in a note's menu."
            : "Nothing in this folder yet. Start a note here, or go back and drag notes onto the folder."
    }

    private func ask(_ p: NamePrompt) {
        promptError = nil
        promptText = p.initial
        prompt = p
    }

    private func commitPrompt() {
        guard let p = prompt else { return }
        let text = promptText
        prompt = nil
        Task {
            do {
                switch p {
                case .create: try await section.create(title: text)
                case .rename(let note): try await section.rename(note, to: text)
                case .createFolder: try await section.createFolder(name: text)
                case .renameFolder(let folder): try await section.renameFolder(folder, to: text)
                }
            } catch {
                // Ask again, saying why.
                promptError = error.localizedDescription
                promptText = text
                prompt = p
            }
        }
    }

    // MARK: Trash

    private func name(of thing: ShelfThing) -> String {
        switch thing {
        case .note(let note): return note.title
        case .folder(let folder): return folder.name
        }
    }

    private func trashQuestion(_ thing: ShelfThing) -> String {
        switch thing {
        case .note(let note): return "Move “\(note.title)” to the Trash?"
        case .folder(let folder):
            let count = section.notes(under: folder.key).count
            let inside = count == 0 ? "" : count == 1 ? " and the note in it" : " and the \(count) notes in it"
            return "Move the folder “\(folder.name)”\(inside) to the Trash?"
        }
    }

    private func deleteQuestion(_ thing: ShelfThing) -> String {
        switch thing {
        case .note(let note): return "“\(note.title)” could not go to the Trash. Delete it for good?"
        case .folder(let folder): return "The folder “\(folder.name)” could not go to the Trash. Delete it and everything in it for good?"
        }
    }

    private func remove(_ thing: ShelfThing, permanently: Bool) async throws {
        switch thing {
        case .note(let note): try await section.remove(note, permanently: permanently)
        case .folder(let folder): try await section.removeFolder(folder, permanently: permanently)
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                crumbs
                Text(section.openFolder?.name ?? "Reference").font(theme.type.heading.font).fontWeight(.bold)
                    .lineLimit(1).truncationMode(.middle)
                Text("\(section.notes(under: section.folder).count)")
                    .font(theme.type.body.face(13 * scale)).foregroundStyle(theme.dimInk.color)
                Spacer(minLength: 4)
                if !compact, !section.notes.isEmpty {
                    sortChips
                    filterField
                }
                if section.canAddFolder { newFolderButton }
            }
            .clearOfTabChip()
            .frame(height: pitch * 1.5)
            if compact, !section.notes.isEmpty {
                HStack(spacing: 8) {
                    sortChips
                    filterField
                }
                .frame(height: pitch)
            }
            if let error = section.lastError {
                HStack(spacing: 6) {
                    Text(error)
                    Button { section.lastError = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
                .font(theme.type.body.face(12 * scale)).foregroundStyle(theme.accent.color)
                .frame(height: pitch)
            }
        }
    }

    /// The way out of the open folder, each step a place to drop a note: on the Mac
    /// every folder it lies in, from the top shelf down; on the phone, which has the
    /// room for one, the folder just above.
    @ViewBuilder private var crumbs: some View {
        if section.openFolder != nil {
            if compact {
                let parent = section.crumbs.last
                Crumb(section: section, label: parent?.name ?? "Reference", target: parent?.key ?? "", back: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Crumb(section: section, label: "Reference", target: "")
                    ForEach(section.crumbs) { folder in
                        Crumb(section: section, label: folder.name, target: folder.key)
                    }
                }
                .layoutPriority(-1)
            }
        }
    }

    private var newFolderButton: some View {
        Button { ask(.createFolder) } label: {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 14 * scale))
                .foregroundStyle(theme.dimInk.color)
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(section.openFolder.map { "New folder in “\($0.name)”" } ?? "New folder")
        .accessibilityLabel("New folder")
    }

    @ViewBuilder private var sortChips: some View {
        ForEach(ReferenceSort.allCases, id: \.self) { sort in
            FilterChip(label: sort.label, isOn: section.sort == sort) { section.sort = sort }
        }
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease").font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.dimInk.color)
            TextField("Filter by title", text: $section.filter)
                .font(theme.type.body.face(13 * scale))
                .textFieldStyle(.plain)
                .focused($filterFocused)
                .onSubmit {
                    // Return opens the one note or folder left.
                    let notes = section.shelf, folders = section.shelfFolders
                    if notes.count == 1, folders.isEmpty { section.open(path: notes[0].path) }
                    else if folders.count == 1, notes.isEmpty { section.showFolder(folders[0].key) }
                }
            if !section.filter.isEmpty {
                Button { section.filter = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                    .buttonStyle(.plain).foregroundStyle(theme.dimInk.color)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .frame(width: compact ? nil : 200)
        .frame(maxWidth: compact ? .infinity : nil)
        .background(RoundedRectangle(cornerRadius: 6).fill(theme.ink.color.opacity(filterFocused ? 0.07 : 0.04)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.ink.color.opacity(filterFocused ? 0.22 : 0.12), lineWidth: 0.5))
        .colorScheme(theme.isDark ? .dark : .light)
    }

    // MARK: Grid

    static let cellWidth: CGFloat = 128
    static let spacing: CGFloat = 22

    /// Built once, not lazily, like the Highlights shelf: a few dozen cells cost nothing.
    private func grid(width: CGFloat) -> some View {
        // A phone's shelf holds two notes a row, each cell half the width.
        let cell = compact ? max(110, floor((width - Self.spacing) / 2)) : Self.cellWidth
        let columns = max(1, Int((width + Self.spacing) / (cell + Self.spacing)))
        let filtering = !section.filter.isEmpty
        let items: [ShelfSlot] = section.shelfFolders.map { .folder($0) } + section.shelf.map { .note($0) } + (filtering ? [] : [.new])
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        let coverWidth = compact ? min(160, cell - 12) : 112
        return VStack(alignment: .leading, spacing: 26) {
            ForEach(rows, id: \.first!.id) { row in
                HStack(alignment: .top, spacing: Self.spacing) {
                    ForEach(row) { slot in
                        switch slot {
                        case .folder(let folder):
                            // A match from further down says where it is.
                            ShelfFolder(section: section, folder: folder, cellWidth: cell, coverWidth: coverWidth,
                                        label: filtering ? section.trail(to: folder.key) : folder.name,
                                        onRename: { ask(.renameFolder(folder)) }, onTrash: { trashing = .folder(folder) })
                        case .note(let note):
                            ShelfNote(section: section, note: note, cellWidth: cell, coverWidth: coverWidth,
                                      place: filtering && note.folder != section.folder ? section.trail(to: note.folder) : nil,
                                      picking: $picking, onRename: { ask(.rename(note)) }, onTrash: { trashing = .note(note) })
                        case .new:
                            NewNoteCard(cellWidth: cell, coverWidth: coverWidth) { ask(.create) }
                        }
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    enum ShelfSlot: Identifiable {
        case folder(ReferenceFolder)
        case note(ReferenceNote)
        case new
        var id: String {
            switch self {
            case .folder(let folder): return "folder:" + folder.key
            case .note(let note): return note.path
            case .new: return "+new"
            }
        }
    }
}

/// One step of the way out of a folder: a click shows that shelf, a note or folder
/// dropped on it is filed there.
struct Crumb: View {
    @Environment(\.notebookTheme) private var theme
    @Bindable var section: ReferenceSection
    let label: String
    /// The folder it leads to; "" is the top shelf.
    let target: String
    /// The phone's one crumb, drawn as a way back.
    var back = false
    @State private var hovering = false
    @State private var targeted = false
    private var scale: CGFloat { theme.type.body.size / 15 }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Button { section.showFolder(target) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    if back { Image(systemName: "chevron.left").font(.system(size: 10 * scale, weight: .semibold)) }
                    Text(label).lineLimit(1).truncationMode(.middle)
                }
                .font(theme.type.body.face(13 * scale, weight: targeted ? .semibold : .regular))
                .foregroundStyle(targeted || hovering ? theme.accent.color : theme.dimInk.color)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(theme.accent.color.opacity(targeted ? 0.2 : 0)))
                .overlay(Capsule().stroke(theme.accent.color.opacity(targeted ? 0.7 : 0), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .dropDestination(for: ReferenceDrag.self) { items, _ in
                section.drop(items, into: target)
                return true
            } isTargeted: { targeted = $0 }
            .help(target.isEmpty ? "Back to the top shelf; drop a note here to take it out of its folder"
                  : "Back to “\(label)”; drop a note here to file it there")
            if !back {
                Image(systemName: "chevron.right").font(.system(size: 8 * scale, weight: .semibold))
                    .foregroundStyle(theme.dimInk.color.opacity(0.7))
            }
        }
        .animation(.easeOut(duration: 0.12), value: targeted)
    }
}

/// A folder on the shelf: a box showing the covers of its first notes, then its name
/// and how many notes it holds. A click opens it; a note or folder dropped on it is
/// filed in it; it can be dragged into another folder itself.
struct ShelfFolder: View {
    @Environment(\.notebookTheme) private var theme
    @Bindable var section: ReferenceSection
    let folder: ReferenceFolder
    let cellWidth: CGFloat
    let coverWidth: CGFloat
    let label: String
    let onRename: () -> Void
    let onTrash: () -> Void
    @State private var hovering = false
    @State private var targeted = false
    private var scale: CGFloat { theme.type.body.size / 15 }

    private var minis: [FolderBox.Mini] {
        section.previews(for: folder).map { FolderBox.Mini(id: $0.path, cover: section.cover(for: $0), title: $0.title) }
    }

    var body: some View {
        let count = section.notes(under: folder.key).count
        VStack(spacing: 8) {
            FolderBox(minis: minis, width: coverWidth, targeted: targeted)
                .standingOnShelf(width: coverWidth, lifted: hovering || targeted, flattened: false)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(label).font(theme.type.body.face(11.5 * scale, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text("\(count)").font(theme.type.body.face(10.5 * scale)).foregroundStyle(theme.dimInk.color)
            }
        }
        .frame(width: cellWidth)
        .contentShape(Rectangle())
        // A tap, not a Button: on the Mac a button keeps the mouse to itself and the drag never starts.
        .onTapGesture { section.showFolder(folder.key) }
        .onHover { hovering = $0 }
        .help(count == 1 ? "\(folder.name): 1 note" : "\(folder.name): \(count) notes")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Folder \(folder.name), \(count) notes")
        .accessibilityAddTraits(.isButton)
        .draggable(ReferenceDrag(kind: .folder, key: folder.key)) {
            FolderBox(minis: minis, width: 72).environment(\.notebookTheme, theme)
        }
        .dropDestination(for: ReferenceDrag.self) { items, _ in
            // A folder dropped on itself is a drag let go where it began.
            section.drop(items.filter { !($0.kind == .folder && $0.key == folder.key) }, into: folder.key)
            return true
        } isTargeted: { targeted = $0 }
        .contextMenu {
            Button("Open") { section.showFolder(folder.key) }
            Button("Rename…", action: onRename)
            let places = section.destinations(for: folder)
            if !places.isEmpty {
                Menu("Move to") {
                    ForEach(places, id: \.self) { key in
                        Button(key.isEmpty ? "Top Shelf" : ReferenceFolder.trail(key)) {
                            section.drop([ReferenceDrag(kind: .folder, key: folder.key)], into: key)
                        }
                    }
                }
            }
            #if canImport(AppKit)
            Button("Show in Finder") { section.revealInFinder(folder) }
            #endif
            Divider()
            Button("Move to Trash", role: .destructive, action: onTrash)
        }
    }
}

/// One note on the shelf: its cover, then when it was last edited (or, for a match
/// from a folder further down, where it is). A click opens it; it can be dragged onto
/// a folder, or onto a step of the way out of the open one.
struct ShelfNote: View {
    @Environment(\.notebookTheme) private var theme
    @Environment(\.compactPage) private var compact
    @Bindable var section: ReferenceSection
    let note: ReferenceNote
    let cellWidth: CGFloat
    let coverWidth: CGFloat
    /// The folder a filtered match lies in, when it is not the open one.
    var place: String? = nil
    @Binding var picking: ReferenceNote?
    let onRename: () -> Void
    let onTrash: () -> Void
    @State private var hovering = false
    private var scale: CGFloat { theme.type.body.size / 15 }

    var body: some View {
        VStack(spacing: 8) {
            NoteCover(cover: section.cover(for: note), title: note.title, width: coverWidth)
                .opacity(note.isPlaceholder ? 0.6 : 1)
                .standingOnShelf(width: coverWidth, lifted: hovering, flattened: false)
            Text(place.map { "in " + $0 } ?? (note.isPlaceholder ? "In iCloud" : Self.edited(note.modified)))
                .font(theme.type.body.face(10.5 * scale)).foregroundStyle(theme.dimInk.color)
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(width: cellWidth)
        .contentShape(Rectangle())
        // A tap, not a Button: on the Mac a button keeps the mouse to itself and the drag never starts.
        .onTapGesture { section.open(path: note.path) }
        .onHover { hovering = $0 }
        .help(note.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(note.title)
        .accessibilityAddTraits(.isButton)
        .draggable(ReferenceDrag(kind: .note, key: note.key)) {
            NoteCover(cover: section.cover(for: note), title: note.title, width: 72).environment(\.notebookTheme, theme)
        }
        .popover(item: compact ? .constant(nil) : popoverBinding, arrowEdge: .trailing) { note in
            CoverPicker(section: section, note: note)
        }
        .contextMenu {
            Button("Open") { section.open(path: note.path) }
            Button("Change Cover…") { picking = note }
            Button("Rename…", action: onRename)
            let places = note.isPlaceholder ? [] : section.destinations(for: note)
            if !places.isEmpty {
                Menu("Move to") {
                    ForEach(places, id: \.self) { key in
                        Button(key.isEmpty ? "Top Shelf" : ReferenceFolder.trail(key)) {
                            section.drop([ReferenceDrag(kind: .note, key: note.key)], into: key)
                        }
                    }
                }
            }
            #if canImport(AppKit)
            Button("Show in Finder") { section.revealInFinder(note) }
            #endif
            Divider()
            Button("Move to Trash", role: .destructive, action: onTrash)
        }
    }

    /// The shelf's popover belongs to the cover it was opened from.
    private var popoverBinding: Binding<ReferenceNote?> {
        Binding(get: { picking?.path == note.path ? picking : nil }, set: { if $0 == nil { picking = nil } })
    }

    static func edited(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Edited today" }
        if calendar.isDateInYesterday(date) { return "Edited yesterday" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        return "Edited " + date.formatted(sameYear ? .dateTime.day().month(.abbreviated) : .dateTime.day().month(.abbreviated).year())
    }
}

/// The last card on the shelf: a dashed outline that starts a new note.
struct NewNoteCard: View {
    @Environment(\.notebookTheme) private var theme
    let cellWidth: CGFloat
    let coverWidth: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: max(2, coverWidth / 40))
                    .strokeBorder(theme.ink.color.opacity(hovering ? 0.45 : 0.25), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .frame(width: coverWidth, height: (coverWidth * 4 / 3).rounded())
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "plus").font(.system(size: coverWidth / 6, weight: .light))
                            Text("New note").font(theme.type.body.face(max(10, coverWidth / 10)))
                        }
                        .foregroundStyle(theme.ink.color.opacity(hovering ? 0.7 : 0.45))
                    }
                Text(" ").font(theme.type.body.face(10.5))
            }
            .frame(width: cellWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Start a new Reference note")
    }
}
