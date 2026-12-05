import SwiftUI
import FoolscapCore

/// The sun at the end of an add field: a click or tap files what is typed straight into
/// Today, as ⌘Return in the field does (`addsToTodayOnCommandReturn`). Return alone still
/// adds to To do. Dim while there is nothing to add.
public struct AddToTodayButton: View {
    @Environment(\.notebookTheme) private var theme
    @Environment(\.compactPage) private var compact
    let enabled: Bool
    let help: String
    let action: () -> Void

    public init(enabled: Bool, help: String = "Add to Today (⌘Return)", action: @escaping () -> Void) {
        self.enabled = enabled
        self.help = help
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "sun.max").font(.system(size: compact ? 15 : 12))
                // A finger needs more room than the glyph.
                .frame(width: compact ? 32 : 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.dimInk.color)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .help(help)
        .accessibilityLabel("Add to Today")
    }
}

public extension View {
    /// ⌘Return while an add field holds the caret files the task straight into Today. The
    /// hidden button is mounted only then, so everywhere else the key stays Format ▸ Mark Task
    /// Done's: a button's shortcut in the key window is found before the menus are asked.
    /// Windows that are not key are searched too, so with a popover in front the press is let
    /// go rather than filing whatever the field was left holding.
    func addsToTodayOnCommandReturn(while focused: Bool, perform action: @escaping () -> Void) -> some View {
        background {
            if focused {
                Button("") { if Platform.notebookWindowIsKey { action() } }
                    .keyboardShortcut(.return, modifiers: [.command]).opacity(0)
            }
        }
    }
}
