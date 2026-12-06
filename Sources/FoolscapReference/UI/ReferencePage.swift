import SwiftUI
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// The Reference tab: the shelf, or one note open in the editor.
struct ReferencePage: View {
    @Environment(\.notebookTheme) private var theme
    @Bindable var section: ReferenceSection

    var body: some View {
        ZStack {
            switch section.mode {
            case .shelf:
                // Each folder's shelf is a view of its own, so one fades into the next from the top.
                ReferenceShelf(section: section)
                    .id(section.folder)
                    .transition(.opacity)
            case .note(let path):
                ReferenceNotePage(section: section, path: path)
                    .id(path)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: section.mode)
        .animation(.easeInOut(duration: 0.18), value: section.folder)
        // No `.foregroundStyle(theme.ink)` here: the shelf's name alert would inherit it, and
        // its text field drew a light theme's dark ink on a dark system alert. Each page
        // sets the ink on its own content instead.
        .task { await section.reload() }
        .onAppear { section.isShown = true }
        .onDisappear { section.isShown = false }
    }
}

/// The settings both apps show for the tab (under its toggle).
struct ReferenceSettingsPane: View {
    @Bindable var section: ReferenceSection

    var body: some View {
        Picker("Order the shelf", selection: $section.sort) {
            Text("By title").tag(ReferenceSort.title)
            Text("Recently edited first").tag(ReferenceSort.edited)
        }
        Text("Notes live in the Reference folder of your notebook, one file each, and the shelf's folders are folders there (three deep at most). The covers are kept beside them in a small file the iPhone reads too.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
