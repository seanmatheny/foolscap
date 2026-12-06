#if canImport(UIKit) && !canImport(AppKit)
import SwiftUI
import FoolscapCore
import FoolscapUI

/// What the bar above the phone's keyboard shows: the tag list while a `#tag` is
/// being typed, else the Format commands.
@MainActor @Observable
public final class EditorAccessoryModel {
    public let tags = TagCompletionModel()
    public var theme: NotebookTheme = .classicBlack
    @ObservationIgnored public var onCommand: (EditorCommand) -> Void = { _ in }
    /// Set when the editor takes pictures: the bar then leads with a photo button.
    @ObservationIgnored public var onPickPhoto: (() -> Void)?
    /// Set when the editor takes attachments: a paperclip after the photo button.
    @ObservationIgnored public var onPickFile: (() -> Void)?
    /// Opens the system find bar over the note.
    @ObservationIgnored public var onFind: (() -> Void)?
    /// True while the caret is in a table's cell: the bar then leads with the table's buttons.
    public var inTable = false
    /// To the next cell (true) or the one before.
    @ObservationIgnored public var onTableStep: (Bool) -> Void = { _ in }

    public init() {}
}

/// A strip of paper above the keyboard: tag suggestions as chips when there are
/// any (a tap completes the tag), otherwise the Format commands the Mac keeps in
/// its menu, as buttons.
public struct EditorAccessoryBar: View {
    public static let height: CGFloat = 44

    @Bindable var model: EditorAccessoryModel

    public init(model: EditorAccessoryModel) { self.model = model }

    private static let commands: [(EditorCommand, String)] = [
        (.bold, "bold"), (.italic, "italic"), (.strikethrough, "strikethrough"), (.highlight, "highlighter"),
        (.code, "chevron.left.forwardslash.chevron.right"),
        (.link, "link"), (.heading1, "1.square"), (.heading2, "2.square"), (.heading3, "3.square"),
        (.bulletList, "list.bullet"), (.numberedList, "list.number"), (.task, "checklist"), (.toggleTaskDone, "checkmark.circle"),
        (.quote, "text.quote"), (.codeBlock, "curlybraces"), (.insertTable, "tablecells"), (.horizontalRule, "minus"),
        (.foldSection, "chevron.up"), (.unfoldSection, "chevron.down"),
    ]

    /// What the bar leads with while the caret is in a table, after the cell steps: a row
    /// (split top and bottom) or a column (split left and right) with a + or − on it.
    /// Until 0.33.0 the column buttons were a bare split and a symbol that does not exist
    /// (`rectangle.split.3x1.slash`), so Delete Column showed as a blank gap.
    private static let tableEdits: [(EditorCommand, rows: Bool, adds: Bool)] = [
        (.tableRowBelow, true, true), (.tableDeleteRow, true, false),
        (.tableColumnRight, false, true), (.tableDeleteColumn, false, false),
    ]
    private static let tableAlignments: [(EditorCommand, String)] = [
        (.tableAlignLeft, "text.alignleft"), (.tableAlignCenter, "text.aligncenter"), (.tableAlignRight, "text.alignright"),
    ]

    private func tableEditButton(_ command: EditorCommand, rows: Bool, adds: Bool) -> some View {
        let theme = model.theme
        return Button { model.onCommand(command) } label: {
            Image(systemName: rows ? "rectangle.split.1x2" : "rectangle.split.2x1")
                .font(.system(size: 17, weight: .medium))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: adds ? "plus.circle.fill" : "minus.circle.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(adds ? theme.accent.color : theme.ink.color)
                        .background(Circle().fill(theme.page.paperColor.color).padding(-1.5))
                        .offset(x: 6, y: 5)
                }
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.ink.color)
        .accessibilityLabel(command.title)
    }

    private func button(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(model.theme.ink.color)
        .accessibilityLabel(label)
    }

    public var body: some View {
        let theme = model.theme
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if model.tags.tags.isEmpty {
                    if model.inTable {
                        button("arrow.left.to.line", label: "Previous Cell") { model.onTableStep(false) }
                        button("arrow.right.to.line", label: "Next Cell") { model.onTableStep(true) }
                        ForEach(Array(Self.tableEdits.enumerated()), id: \.offset) { _, entry in
                            tableEditButton(entry.0, rows: entry.rows, adds: entry.adds)
                        }
                        ForEach(Array(Self.tableAlignments.enumerated()), id: \.offset) { _, entry in
                            button(entry.1, label: entry.0.title) { model.onCommand(entry.0) }
                        }
                        Rectangle().fill(theme.ink.color.opacity(0.2)).frame(width: 1, height: 22).padding(.horizontal, 4)
                    }
                    if let pick = model.onPickPhoto {
                        Button(action: pick) {
                            Image(systemName: "photo")
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 40, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.ink.color)
                        .accessibilityLabel("Insert Photo")
                    }
                    if let pickFile = model.onPickFile {
                        Button(action: pickFile) {
                            Image(systemName: "paperclip")
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 40, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.ink.color)
                        .accessibilityLabel("Attach File")
                    }
                    if let find = model.onFind {
                        Button(action: find) {
                            Image(systemName: "text.magnifyingglass")
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 40, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.ink.color)
                        .accessibilityLabel("Find in Note")
                    }
                    ForEach(Array(Self.commands.enumerated()), id: \.offset) { _, entry in
                        Button { model.onCommand(entry.0) } label: {
                            Image(systemName: entry.1)
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 40, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.ink.color)
                        .accessibilityLabel(entry.0.title)
                    }
                } else {
                    ForEach(Array(model.tags.tags.enumerated()), id: \.element) { i, tag in
                        let selected = i == model.tags.selection
                        Button { model.tags.pick(tag) } label: {
                            Text("#" + tag)
                                .font(theme.type.body.face(15, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.ink.color : theme.accent.color)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .background(RoundedRectangle(cornerRadius: 8).fill(theme.accent.color.opacity(selected ? 0.18 : 0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: Self.height)
        }
        .frame(height: Self.height)
        .background {
            ZStack {
                theme.page.paperColor.color
                TextureOverlay(tile: theme.page.textureTile, opacity: theme.page.textureOpacity, blend: theme.page.textureBlend)
            }
            .overlay(alignment: .top) { Rectangle().fill(theme.ink.color.opacity(0.15)).frame(height: 0.5) }
        }
        .environment(\.notebookTheme, theme)
        .colorScheme(theme.isDark ? .dark : .light)
    }
}
#endif
