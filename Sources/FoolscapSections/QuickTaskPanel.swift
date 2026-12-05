#if canImport(AppKit)
import AppKit
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// A floating, non-activating panel for jotting a task from anywhere.
/// Return appends it to Tasks.md under To do; ⌘Return, or the sun at the field's end,
/// appends it straight into Today; Escape dismisses.
@MainActor
public final class QuickTaskPanel: NSObject, NSTextFieldDelegate {
    public static let shared = QuickTaskPanel()
    private var panel: NSPanel?
    private let field = NSTextField()
    /// The sun at the field's end: a click files the task into Today, as ⌘Return does.
    private let sun = NSButton()
    private let hint = NSTextField(labelWithString: "")
    private var library: NotebookLibrary?
    private var theme: NotebookTheme = .classicBlack
    private var confirmTimer: Timer?
    /// Tags for `#` completion, fetched when the panel opens.
    private var knownTags: [String] = []
    private let tagPopup = TagCompletionPopup()
    /// The `#tag` the open list would replace.
    private var popupPartial: TagCompletion.Partial?
    /// A tag just accepted or dismissed, so the list does not reopen over it.
    private var dismissedTag: (location: Int, word: String)?

    public func toggle(library: NotebookLibrary, theme: NotebookTheme) {
        if let panel, panel.isVisible { dismiss(); return }
        show(library: library, theme: theme)
    }

    public func show(library: NotebookLibrary, theme: NotebookTheme) {
        self.library = library
        self.theme = theme
        knownTags = library.knownTags
        let panel = self.panel ?? makePanel()
        style(panel)
        field.stringValue = ""
        dismissedTag = nil
        hint.stringValue = "↩ adds to Tasks · ⌘↩ adds to Today · #tags welcome · Esc closes"
        if let screen = NSScreen.main {
            let size = panel.frame.size
            let origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 140)
            panel.setFrameOrigin(origin)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.selectText(nil)
    }

    public func dismiss() {
        hideTagList()
        panel?.orderOut(nil)
    }

    /// Borderless panels refuse key status by default; this one must take
    /// keyboard input without activating the app.
    final class KeyablePanel: NSPanel {
        var onCancel: (() -> Void)?
        var onCommandReturn: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { onCancel?() }
        override func resignKey() { super.resignKey(); onCancel?() }

        /// ⌘Return is taken here, where the key window is asked before the menu bar: left to
        /// the menus it is Format ▸ Mark Task Done, whose action falls through to the note in
        /// the notebook window behind and re-marks the line its caret is on.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            if isVisible, isKeyWindow, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76, flags == .command {
                onCommandReturn?()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 88),
                                 styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: false)
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.onCommandReturn = { [weak self] in self?.commandReturn() }
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true

        let paper = PaperView()
        paper.frame = panel.contentView!.bounds
        paper.autoresizingMask = [.width, .height]
        panel.contentView = paper

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = "New task…"
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        field.frame = NSRect(x: 22, y: 40, width: 446, height: 30)
        field.autoresizingMask = [.width]
        paper.addSubview(field)

        sun.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "Add to Today")
        sun.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        sun.imagePosition = .imageOnly
        sun.isBordered = false
        // The caret stays in the field through a click on the sun.
        sun.refusesFirstResponder = true
        sun.toolTip = "Add to Today (⌘Return)"
        sun.target = self
        sun.action = #selector(submitToday)
        sun.frame = NSRect(x: 472, y: 43, width: 26, height: 26)
        sun.autoresizingMask = [.minXMargin]
        paper.addSubview(sun)

        hint.frame = NSRect(x: 24, y: 14, width: 472, height: 16)
        hint.autoresizingMask = [.width]
        paper.addSubview(hint)
        self.panel = panel
        return panel
    }

    private func style(_ panel: NSPanel) {
        guard let paper = panel.contentView as? PaperView else { return }
        paper.paperColor = theme.page.paperColor.nsColor
        paper.texture = FoolscapUIResources.texture(theme.page.textureTile)
        paper.textureOpacity = theme.page.textureOpacity
        paper.textureBlend = theme.page.textureBlend == .screen ? .screen : theme.page.textureBlend == .multiply ? .multiply : .softLight
        paper.accent = theme.accent.nsColor
        paper.needsDisplay = true
        field.font = theme.type.body.nsFont.withSize(19)
        field.textColor = theme.ink.nsColor
        field.placeholderAttributedString = NSAttributedString(string: "New task…", attributes: [
            .font: theme.type.body.nsFont.withSize(19), .foregroundColor: theme.dimInk.nsColor.withAlphaComponent(0.5)])
        hint.font = NSFont(name: theme.type.body.family ?? "Charter", size: 11) ?? .systemFont(ofSize: 11)
        hint.textColor = theme.dimInk.nsColor
        sun.contentTintColor = theme.dimInk.nsColor
    }

    /// Return: the task goes under To do.
    @objc private func submit() { file(into: .notStarted) }

    /// The sun: the task goes straight into Today.
    @objc private func submitToday() { file(into: .today) }

    /// ⌘Return: the tag list takes it as it takes Return, so a half-typed tag is never
    /// filed; with no list up the task goes straight into Today.
    private func commandReturn() {
        if tagPopup.isVisible, let tag = tagPopup.selectedTag { acceptTag(tag); return }
        file(into: .today)
    }

    private func file(into status: TaskStatus) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let library else { dismiss(); return }
        hideTagList()
        Task { await library.addStandaloneTask(text, status: status) }
        field.stringValue = ""
        hint.stringValue = "Added “\(text.prefix(40))” to \(status == .today ? "Today" : "Tasks")."
        confirmTimer?.invalidate()
        confirmTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if tagPopup.isVisible {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): tagPopup.move(-1); return true
            case #selector(NSResponder.moveDown(_:)): tagPopup.move(1); return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                if let tag = tagPopup.selectedTag { acceptTag(tag); return true }
            case #selector(NSResponder.cancelOperation(_:)):
                if let partial = popupPartial {
                    dismissedTag = (partial.range.location, (textView.string as NSString).substring(with: partial.range))
                }
                hideTagList()
                return true
            default: hideTagList()   // caret moves leave the tag; edits reopen the list
            }
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { dismiss(); return true }
        return false
    }

    // MARK: Tag completion

    /// The themed tag list (as in the editor) under a `#tag` being typed; ↑/↓
    /// choose, Return or Tab accept, Escape closes the list, then the panel.
    public func controlTextDidChange(_ obj: Notification) { updateTagList() }

    private func updateTagList() {
        guard let panel, panel.isVisible, let editor = field.currentEditor() as? NSTextView,
              editor.selectedRange().length == 0,
              let partial = TagCompletion.partial(in: editor.string, caret: editor.selectedRange().location) else { hideTagList(); return }
        let word = (editor.string as NSString).substring(with: partial.range)
        if let dismissed = dismissedTag, dismissed.location == partial.range.location, dismissed.word == word { hideTagList(); return }
        let matches = TagCompletion.matches(for: partial.text, in: knownTags)
        let anchor = editor.firstRect(forCharacterRange: partial.range, actualRange: nil)
        guard !matches.isEmpty, anchor != .zero else { hideTagList(); return }
        popupPartial = partial
        tagPopup.show(tags: matches, theme: theme, below: anchor, in: panel) { [weak self] tag in self?.acceptTag(tag) }
    }

    private func hideTagList() {
        popupPartial = nil
        tagPopup.hide()
    }

    private func acceptTag(_ tag: String) {
        guard let partial = popupPartial, let editor = field.currentEditor() as? NSTextView else { return }
        hideTagList()
        let word = "#" + tag + " "
        dismissedTag = (partial.range.location, "#" + tag)
        editor.insertText(word, replacementRange: partial.range)
    }

    /// Rounded paper card with the theme's texture and an accent rule.
    final class PaperView: NSView {
        var paperColor: NSColor = .white
        var texture: NSImage?
        var textureOpacity: CGFloat = 0.5
        var textureBlend: NSCompositingOperation = .softLight
        var accent: NSColor = .red
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
            paperColor.setFill(); path.fill()
            if let texture {
                // Tile the greyscale texture with soft light, like the SwiftUI pages do.
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                let tile = texture.size
                var y: CGFloat = 0
                while y < bounds.height {
                    var x: CGFloat = 0
                    while x < bounds.width {
                        texture.draw(in: NSRect(x: x, y: y, width: tile.width, height: tile.height), from: .zero,
                                     operation: textureBlend, fraction: textureOpacity)
                        x += tile.width
                    }
                    y += tile.height
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            NSColor.black.withAlphaComponent(0.2).setStroke(); path.lineWidth = 0.5; path.stroke()
            accent.withAlphaComponent(0.7).setFill()
            NSRect(x: 22, y: 36, width: bounds.width - 44, height: 1).fill()
        }
    }
}
#endif
