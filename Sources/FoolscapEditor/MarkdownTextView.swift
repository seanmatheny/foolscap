import UniformTypeIdentifiers
import FoolscapCore
import FoolscapStore
import FoolscapUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// Editor geometry.
enum EditorMetrics {
    static var leftInset: CGFloat { PageRuling.textLeft }
    static var rightInset: CGFloat { PageRuling.textRight }
    static let marginRuleOffset: CGFloat = RulingView.marginRuleOffset   // red line sits this far left of the text
    static var topLines: CGFloat { PageColumn.topLines }   // ruled lines above the first text line
    /// The header (today's tasks) ends where the Tasks tab's rows do.
    static var headerRightInset: CGFloat { PageRuling.textRight + 8 }
}

/// Where the ruled lines fall on a page, shared by the editor and the SwiftUI
/// pages (the Tasks tab) so the ruling does not move between tabs.
public enum PageRuling {
    /// Left edge of the text column; the margin rule sits `RulingView.marginRuleOffset` left of it.
    /// The numbers are `PageColumn`'s (FoolscapUI), shared with the pages that have no editor.
    public static var textLeft: CGFloat {
        get { PageColumn.textLeft }
        set { PageColumn.textLeft = newValue }
    }
    /// Paper left clear on the right of the text.
    public static var textRight: CGFloat {
        get { PageColumn.textRight }
        set { PageColumn.textRight = newValue }
    }

    /// From the top of a line's band to its rule: just under the baseline of a
    /// line set in the top heading (a daily note's date), whose lower baseline
    /// every page's ruling follows.
    @MainActor public static func ruleOffset(_ palette: EditorPalette) -> CGFloat {
        let key = "\(palette.headings[0].fontName)/\(palette.headings[0].pointSize)/\(palette.pitch)"
        if let cached = ruleOffsets[key] { return cached }
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = palette.pitch
        ps.maximumLineHeight = palette.pitch
        let storage = NSTextStorage(string: "# Today\n", attributes: [.font: palette.headings[0], .paragraphStyle: ps])
        let content = NSTextContentStorage()
        content.textStorage = storage
        let layout = NSTextLayoutManager()
        content.addTextLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 1000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.textContainer = container
        var baseline = palette.pitch * 0.78
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let line = fragment.textLineFragments.first, line.glyphOrigin.y > 0 { baseline = line.glyphOrigin.y }
            return false
        }
        let offset = baseline + 3.5
        ruleOffsets[key] = offset
        return offset
    }


    /// How far a band of SwiftUI rows `pitch` tall (the Tasks tab's) moves down so each
    /// row's rule falls 4 pt above its bottom, where it sits on the Tasks tab.
    @MainActor public static func rowShift(_ palette: EditorPalette) -> CGFloat { ruleOffset(palette) - (palette.pitch - 4) }

    @MainActor private static var ruleOffsets: [String: CGFloat] = [:]
}

/// A TextKit 2 text view whose storage is the document's markdown. Draws the
/// paper ruling itself so lines scroll with the text and text sits on them.
/// What an editor may do beyond editing text. A scratch editor over text that
/// must never leave memory (the Secrets tab) turns everything off: no attachment
/// files, no link-preview cache, no fold memory in the defaults, no spell checker.
public struct EditorFeatures: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// Pasted and dropped images are written to `Attachments/` and linked.
    public static let attachments = EditorFeatures(rawValue: 1 << 0)
    /// URL lines get a link card, fetched and cached under Application Support.
    public static let linkPreviews = EditorFeatures(rawValue: 1 << 1)
    /// Folded headings are remembered in the defaults by note path and heading text.
    public static let foldMemory = EditorFeatures(rawValue: 1 << 2)
    /// Continuous spell checking.
    public static let textChecking = EditorFeatures(rawValue: 1 << 3)
    public static let all: EditorFeatures = [.attachments, .linkPreviews, .foldMemory, .textChecking]
}

#if canImport(AppKit)

public final class MarkdownTextView: NSTextView {
    var palette: EditorPalette
    let styler: MarkdownStyler
    let document: NoteDocument
    let features: EditorFeatures
    private(set) lazy var overlays = OverlayController(textView: self)
    private var syncingOverlays = false
    /// Known tags for `#` completion, most used first (set by the editor wrapper).
    var knownTags: () -> [String] = { [] }
    private var completionScheduled = false
    /// The last word accepted (or dismissed) from the tag list, so the list does
    /// not pop straight back up over it.
    private var lastCompletion: (location: Int, word: String)?
    private let tagPopup = TagCompletionPopup()
    /// The `#tag` the open list would replace.
    private var popupPartial: TagCompletion.Partial?
    /// Folding: the "n lines" pills drawn after folded headings (for clicks), the
    /// heading under the pointer, and the tracking area that follows it.
    var foldPills: [Int: NSRect] = [:]
    var hoverHeading: Int?
    var foldTracking: NSTrackingArea?
    /// The task line whose `[ ]` mark is under the pointer (tinted, to say it is clickable).
    var hoverTaskMark: Int?

    public init(document: NoteDocument, palette: EditorPalette, features: EditorFeatures = .all) {
        self.palette = palette
        self.document = document
        self.features = features
        self.styler = MarkdownStyler(palette: palette)
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = document.textStorage
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        super.init(frame: .zero, textContainer: container)
        configure()
        styler.onStyled = { [weak self] in self?.overlaysChanged() }
        styler.host = self
        // Sections folded on an earlier visit stay folded; toggles are remembered by
        // the note's path and the heading's text (never written into the file).
        if features.contains(.foldMemory) { styler.foldedHeadings = FoldMemory.folded(for: document.path) }
        styler.onFoldsChanged = { [weak self] firstLine in
            guard let self else { return }
            if self.features.contains(.foldMemory) {
                let present = Set(self.styler.blockMap.lines.compactMap { line -> String? in
                    if case .heading = line.kind { return MarkdownStyler.foldKey(line) }
                    return nil
                })
                FoldMemory.save(self.styler.foldedHeadings.intersection(present), for: self.document.path)
            }
            self.needsDisplay = true
            self.foldsLaidOut(fromLine: firstLine)
        }
        styler.attach(to: document.textStorage)
        if features.contains(.attachments) { registerForDraggedTypes(registeredDraggedTypes + [.fileURL, .png, .tiff]) }
        if !features.contains(.textChecking) { isContinuousSpellCheckingEnabled = false }
        ready = true
    }

    /// True when the characters at `range` are code: a fenced block's lines, or an
    /// inline `span` (the styler gives those the code background). The spell checker
    /// is told to leave them alone.
    public func isCode(_ range: NSRange) -> Bool {
        if let line = styler.blockMap.line(at: range.location) {
            // A table's lines are hidden under its grid: a mark there would show as a speck.
            if styler.gridTable(atLine: line.index) != nil { return true }
            switch line.kind {
            case .fenceOpen, .fenceInside, .fenceClose: return true
            default: break
            }
        }
        guard let storage = textStorage, range.location < storage.length else { return false }
        let bg = storage.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor
        return bg == palette.codeBackground
    }

    /// The checker's results are dropped for code and tables by the delegate, but a word
    /// typed into a cell is marked as the caret leaves it without passing that way, and
    /// its dot showed as a red speck at the row's edge: no mark is ever set on a table's line.
    public override func setSpellingState(_ value: Int, range charRange: NSRange) {
        if value != 0, let line = styler.blockMap.line(at: charRange.location), styler.gridTable(atLine: line.index) != nil { return }
        super.setSpellingState(value, range: charRange)
    }

    /// Plain-text views only declare text as pasteable, which disables the
    /// Paste menu item (and ⌘V) whenever the clipboard holds a screenshot.
    public override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.png, .tiff, .fileURL]
    }

    // MARK: Active line (markdown syntax is revealed only where the caret is)

    private var lastCaret = 0
    /// The selection as it last stood: a selection that grows into a table is judged by where it began.
    private var lastSelection = NSRange(location: 0, length: 0)

    /// Set once `init` is through: the selection hook may run from AppKit's own setup before then.
    private var ready = false

    public override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        var ranges = ranges
        // A caret never lands inside a folded section, rests on a picture or card line only at
        // its end, where the block shows selected, and in a table only inside a cell
        // (`restingCaret`); a selection keeps to one cell or takes the table whole.
        if ranges.count == 1, ranges[0].rangeValue.length == 0 {
            let caret = ranges[0].rangeValue.location
            let resting = restingCaret(caret, lastCaret: lastCaret)
            if resting != caret { ranges = [NSValue(range: NSRange(location: resting, length: 0))] }
        } else if ready, ranges.count == 1 {
            let asked = ranges[0].rangeValue
            let resting = restingSelection(asked, previous: lastSelection)
            if resting != asked { ranges = [NSValue(range: resting)] }
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if ranges.count == 1 {
            lastSelection = ranges[0].rangeValue
            if lastSelection.length == 0 { lastCaret = lastSelection.location }
        }
        if ready {
            overlays.selectionChanged()
            // In a table the caret is the grid's to draw: the text view's own would be a speck
            // in the row's hairline. On a picture, card or attached file it would be a speck on
            // the block's 1 pt line above its top-left corner (2026-12-06): the block's accent
            // outline already says where the caret is.
            let caret: NSColor = selectionIsInTable || blockUnderCaret != nil ? .clear : palette.ink
            if insertionPointColor != caret { insertionPointColor = caret }
            if selectionIsInTable { scheduleTableCaretReveal() }
        }
        invalidate(lines: styler.selectionChanged())
        scheduleTagListUpdate(open: false)
    }

    private var tableRevealScheduled = false

    /// Bring a caret in a table into view. The text view scrolls to the caret's line itself,
    /// but that line is the hairline at the top of the row: in a row of wrapped cells the caret
    /// may be several lines under it.
    private func scheduleTableCaretReveal() {
        guard !tableRevealScheduled else { return }
        tableRevealScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tableRevealScheduled = false
            let selection = self.selectedRange()
            guard self.window != nil, selection.length == 0 else { return }
            self.layoutSubtreeIfNeeded()
            guard let bar = self.overlays.gridCaretRect(for: selection.location) else { return }
            self.scrollToVisible(bar.insetBy(dx: 0, dy: -self.palette.pitch / 2))
        }
    }

    // MARK: Tables

    /// The grid drawn over a table's lines (`OverlayController.syncTables`).
    func addTableGrid(_ grid: TableGridView) { addSubview(grid) }

    /// The one net under every edit: inside a table, text changes only within a cell or by
    /// whole lines (`tableAllowsEdit`), so no key, drop or service can cut a pipe. Undo and
    /// redo put back what was there and pass.
    public override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if ready, let replacementStrings, replacementStrings.count == affectedRanges.count,
           undoManager?.isUndoing != true, undoManager?.isRedoing != true {
            for (range, text) in zip(affectedRanges, replacementStrings) where !tableAllowsEdit(range.rangeValue, replacement: text) {
                return false
            }
        }
        return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
    }

    /// Where a character is on the screen, for the tag list and the input methods' windows: in
    /// a table that is the grid's cell, not the hidden line the character is written on.
    public override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if ready, let window, let bar = overlays.gridCaretRect(for: range.location) {
            actualRange?.pointee = range
            return window.convertToScreen(convert(bar, to: nil))
        }
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
    }

    /// Lay the overlays out now rather than a turn later: a view made only to be printed (the
    /// PDF export) is drawn before the run loop turns, and its tables would have no rows' room.
    public func prepareForPrinting() {
        keepsInsets = true
        overlaysChanged()
        if let tlm = textLayoutManager { tlm.ensureLayout(for: tlm.documentRange) }
        overlays.reposition()
    }

    /// Set for a view that is only printed: the insets its maker chose stay as they are.
    private var keepsInsets = false

    // MARK: Tag completion

    /// A themed list of known tags under a `#tag` being typed. It opens by itself
    /// at the `#` (after the first letter at the start of a line, where `#` is
    /// usually a heading) and narrows as typing goes on; ↑/↓ choose, Return, Tab
    /// or a click accept, Escape closes, and a space or punctuation simply ends
    /// the tag as typed.
    public override func didChangeText() {
        super.didChangeText()
        // The whole band of every edited line: TextKit redraws only the new fragment's width,
        // which left an outdented item's ring, or a rule's dashes, where they had been.
        invalidate(lines: styler.takeEditedLines())
        scheduleTagListUpdate(open: true)
    }

    /// Re-check after the edit or selection change has settled (the styler and
    /// AppKit are still mid-update when these hooks run).
    private func scheduleTagListUpdate(open: Bool) {
        guard !completionScheduled, open || tagPopup.isVisible else { return }
        completionScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.completionScheduled = false
            self?.updateTagList(open: open)
        }
    }

    /// Show, refresh or hide the list for the tag at the caret; `open` is false
    /// for caret moves and scrolling, which only keep an open list up to date.
    private func updateTagList(open: Bool) {
        guard let window, window.isKeyWindow, window.firstResponder === self, selectedRange().length == 0, !hasMarkedText(),
              open || tagPopup.isVisible,
              let partial = TagCompletion.partial(in: string, caret: selectedRange().location) else { hideTagList(); return }
        let ns = string as NSString
        if partial.text.isEmpty {
            let lineStart = ns.lineRange(for: NSRange(location: partial.range.location, length: 0)).location
            if partial.range.location == lineStart { hideTagList(); return }
        }
        let word = ns.substring(with: partial.range)
        if let last = lastCompletion, last.location == partial.range.location, last.word == word { hideTagList(); return }
        let matches = TagCompletion.matches(for: partial.text, in: knownTags())
        guard !matches.isEmpty else { hideTagList(); return }
        let anchor = firstRect(forCharacterRange: partial.range, actualRange: nil)
        guard anchor != .zero else { hideTagList(); return }
        popupPartial = partial
        tagPopup.show(tags: matches, theme: palette.theme, below: anchor, in: window) { [weak self] tag in
            self?.acceptTag(tag)
        }
    }

    private func hideTagList() {
        popupPartial = nil
        tagPopup.hide()
    }

    private func acceptTag(_ tag: String) {
        guard let partial = popupPartial else { return }
        let word = "#" + tag
        lastCompletion = (partial.range.location, word)
        hideTagList()
        insertText(word, replacementRange: partial.range)
    }

    public override func doCommand(by selector: Selector) {
        if tagPopup.isVisible {
            switch selector {
            case #selector(moveUp(_:)): tagPopup.move(-1); return
            case #selector(moveDown(_:)): tagPopup.move(1); return
            case #selector(insertNewline(_:)), #selector(insertTab(_:)):
                if let tag = tagPopup.selectedTag { acceptTag(tag); return }
            case #selector(cancelOperation(_:)):
                if let partial = popupPartial {
                    lastCompletion = (partial.range.location, (string as NSString).substring(with: partial.range))
                }
                hideTagList()
                return
            default: break
            }
        }
        super.doCommand(by: selector)
    }

    public override func resignFirstResponder() -> Bool {
        hideTagList()
        let resigned = super.resignFirstResponder()
        if resigned, ready { overlays.focusChanged() }
        return resigned
    }

    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became, ready { overlays.focusChanged() }
        return became
    }

    /// Set by the editor wrapper: the view takes the keys whenever it enters a window
    /// and nothing else there is being typed into.
    var claimsFocusWhenShown = false

    /// Make this view the first responder unless a text field is being edited (the
    /// search palette, a task's title): a window whose first responder is itself or a
    /// hosting view sends ⌘V and keystrokes nowhere. An earlier editor still fading out
    /// of the page is not spared, since the keys are the new note's.
    func claimFocusIfFree() {
        guard let window, isEditable else { return }
        let current = window.firstResponder
        if current === self { return }
        if let field = current as? NSTextView, field.isFieldEditor { return }
        window.makeFirstResponder(self)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { hideTagList() }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        if let clip = enclosingScrollView?.contentView {
            // Scrolling carries the tag away from the list: follow it (or close when it leaves).
            NotificationCenter.default.addObserver(self, selector: #selector(tagListContextMoved), name: NSView.boundsDidChangeNotification, object: clip)
        }
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(tagListContextLost), name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: window)
        }
        if window != nil, claimsFocusWhenShown {
            // After the pass that attached the view, not inside it: the responder change
            // restyles the selection's lines.
            DispatchQueue.main.async { [weak self] in self?.claimFocusIfFree() }
        }
    }

    @objc private func tagListContextMoved() {
        if tagPopup.isVisible { updateTagList(open: false) }
        // `layout()` does not run on a scroll: pictures coming near decode, far ones let go.
        overlays.cullDistantPictures()
    }
    @objc private func tagListContextLost() {
        hideTagList()
        overlays.focusChanged()
    }
    @objc private func windowBecameKey() { overlays.focusChanged() }

    // MARK: Overlays

    /// An overlay's size changed or it went away (e.g. its image finished decoding).
    func refreshOverlays() { overlaysChanged() }

    /// Printing (PDF export) draws synchronously: images still decoding would be blank.
    public override func beginDocument() {
        overlays.finishDecodingNow()
        super.beginDocument()
    }

    public override func endDocument() {
        super.endDocument()
        overlays.holdsEveryPicture = false
        overlays.cullDistantPictures()
    }

    // MARK: Header

    /// A view laid under the note's opening heading (today's Today-status tasks), in
    /// space the styler reserves below that line, so it sits on the ruling and
    /// scrolls with the note. The text storage is untouched.
    var headerView: NSView? {
        didSet {
            guard headerView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let headerView { addSubview(headerView) }
            refreshOverlays()
        }
    }

    /// The header's own height; the space reserved for it is rounded up to whole ruled lines.
    var headerHeight: CGFloat = 0 {
        didSet { if headerHeight != oldValue { refreshOverlays() } }
    }

    var headerReservation: CGFloat {
        guard headerView != nil, headerHeight > 0 else { return 0 }
        return ceil(headerHeight / palette.pitch - 0.01) * palette.pitch
    }

    /// The line the header sits under: the opening heading (a daily note's date).
    /// Nil when the note does not open with one; the header then heads the page.
    var headerAnchor: Int? {
        guard let first = styler.blockMap.lines.first, case .heading = first.kind else { return nil }
        return 0
    }

    /// Without a heading to sit under, the header takes whole lines above the text.
    private func updateTopInset() {
        guard !keepsInsets else { return }
        let top = palette.pitch * EditorMetrics.topLines + (headerAnchor == nil ? headerReservation : 0)
        if textContainerInset.height != top {
            textContainerInset = NSSize(width: EditorMetrics.leftInset, height: top)
        }
    }

    /// Under its line, moved down as the Tasks tab's rows are so each row sits on a rule.
    private func positionHeader() {
        guard let headerView else { return }
        var top = palette.pitch * EditorMetrics.topLines
        if let anchor = headerAnchor, let bottom = lineBottom(for: styler.blockMap.lines[anchor].range) { top = bottom }
        let width = max(120, bounds.width - EditorMetrics.leftInset - EditorMetrics.headerRightInset)
        headerView.frame = NSRect(x: EditorMetrics.leftInset, y: top + PageRuling.rowShift(palette),
                                  width: width, height: max(1, headerHeight))
    }

    // MARK: Footer

    /// A view laid after the note's last line (the day's handwritten Scribe pages),
    /// scrolling with the note on the ruling. The last paragraph carries no trailing
    /// spacing to reserve in, so the room comes from the view's minimum height.
    var footerView: NSView? {
        didSet {
            guard footerView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let footerView { addSubview(footerView) }
            updateMinSize()
            needsLayout = true
        }
    }

    var footerHeight: CGFloat = 0 {
        didSet { if footerHeight != oldValue { updateMinSize(); needsLayout = true } }
    }

    var footerReservation: CGFloat {
        guard footerView != nil, footerHeight > 0 else { return 0 }
        return ceil(footerHeight / palette.pitch - 0.01) * palette.pitch
    }

    /// The visible page height: the view is never shorter, so the ruling fills it.
    var visibleHeight: CGFloat = 0 {
        didSet { if visibleHeight != oldValue { updateMinSize(); needsLayout = true } }
    }

    /// Where the text ends, including the empty last line.
    var textBottom: CGFloat {
        (textLayoutManager?.usageBoundsForTextContainer.maxY ?? 0) + textContainerInset.height + overlays.trailingTableRoom
    }

    /// Tall enough for the page, for the footer a line under the text, and for a table whose
    /// last row is the note's last line.
    func updateMinSize() {
        var needed = visibleHeight
        if footerReservation > 0 { needed = max(needed, textBottom + palette.pitch + footerReservation + palette.pitch) }
        if overlays.trailingTableRoom > 0 { needed = max(needed, textBottom + palette.pitch) }
        if minSize.height != needed {
            minSize = NSSize(width: 0, height: needed)
            sizeToFit()
        }
    }

    private func positionFooter() {
        guard let footerView else { return }
        let width = max(120, bounds.width - EditorMetrics.leftInset - EditorMetrics.headerRightInset)
        footerView.frame = NSRect(x: EditorMetrics.leftInset, y: textBottom + palette.pitch + PageRuling.rowShift(palette),
                                  width: width, height: max(1, footerHeight))
    }

    private func overlaysChanged() {
        guard !syncingOverlays else { return }
        syncingOverlays = true
        defer { syncingOverlays = false }
        updateTopInset()
        updateMinSize()
        let before = styler.overlayHeights
        if overlays.sync(map: styler.blockMap) {
            // Lines moved: the selected block follows the caret, not its old line number.
            overlays.select(line: blockUnderCaret?.index)
            let after = styler.overlayHeights
            let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
            if !changed.isEmpty {
                styler.restyle(lines: Array(changed))
                if let first = changed.min() {
                    if styler.isProcessingEdit {
                        // The edit that made or moved the overlay (a pasted picture, an address on
                        // its own line) is still being processed: TextKit 2's content storage learns
                        // of the new characters only after the styler's callback returns, so a
                        // viewport laid out now caches fragments over the old paragraphs, and the
                        // next layout pass reads past the text and throws (the paste crash of
                        // 2026-10-26). Lay out once the edit is through.
                        DispatchQueue.main.async { [weak self] in self?.relayout(fromLine: first) }
                    } else {
                        relayout(fromLine: first)
                    }
                }
            }
            needsDisplay = true
        }
        // layout() redraws the backdrops if the text under them moved.
        needsLayout = true
    }

    /// A paragraph that grew (the header's room under the heading, a picture's) moves every
    /// line after it; TextKit 2 relays the edited paragraph alone and the viewport keeps drawing
    /// the rest at their old places, so lay out again from there to the end. Never from inside
    /// the storage's edit processing: see `overlaysChanged`.
    /// A section opened or closed: every line under it moved at once. Lay out from its heading
    /// now (or, inside an edit, once it is through) and again a turn later, once the view has
    /// taken its new height and the scroll position has settled.
    private func foldsLaidOut(fromLine first: Int) {
        let again = { [weak self] in
            guard let self else { return }
            self.relayout(fromLine: min(first, max(0, self.styler.blockMap.lines.count - 1)), ensuring: true)
            self.foldsSettled()
        }
        if !styler.isProcessingEdit { again() }
        DispatchQueue.main.async(execute: again)
    }

    private func foldsSettled() {
        updateMinSize()
        needsLayout = true
        needsDisplay = true
    }

    /// `ensuring` lays out every line from there to the end first, rather than leaving the lines
    /// past the viewport to TextKit's estimates (a fold moves all of them at once).
    private func relayout(fromLine first: Int, ensuring: Bool = false) {
        guard let lm = textLayoutManager, first < styler.blockMap.lines.count,
              let from = lm.location(lm.documentRange.location, offsetBy: styler.blockMap.lines[first].range.location),
              let range = NSTextRange(location: from, end: lm.documentRange.endLocation) else { return }
        lm.invalidateLayout(for: range)
        if ensuring { lm.ensureLayout(for: range) }
        lm.textViewportLayoutController.layoutViewport()
    }

    public override func layout() {
        super.layout()
        positionHeader()
        positionFooter()
        updateMinSize()
        if overlays.reposition() {
            // Width changed: reserve new heights on the next turn of the run loop.
            DispatchQueue.main.async { [weak self] in self?.overlaysChanged() }
        }
        // Ruling and code backdrops are ours, not TextKit's: redraw them when they moved.
        let visible = decorations(in: visibleRect)
        if visible != laidOutDecorations || bounds.size != laidOutSize {
            laidOutDecorations = visible
            laidOutSize = bounds.size
            needsDisplay = true
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    // MARK: Paste and drop

    public override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        stepOffBlock()
        if pasteImage(from: pb) { return }
        // Into a cell: as one line, its pipes escaped (`insertMarkdown`); a web address is not
        // given a line of its own there.
        if selectionIsInTable {
            if let text = pb.string(forType: .string) { insertMarkdown(text.trimmingCharacters(in: .newlines), ownLine: false) }
            return
        }
        // A bare web address becomes a link or a card's line only where the editor shows
        // link cards; elsewhere (the Secrets editor) it is pasted where the caret is.
        if features.contains(.linkPreviews), let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme), !s.contains(" ") {
            if selectedRange().length > 0, let selected = (string as NSString?)?.substring(with: selectedRange()) {
                insertMarkdown("[\(selected)](\(s))", ownLine: false)
            } else {
                insertMarkdown(s, ownLine: true)
            }
            return
        }
        pasteAsPlainText(sender)
    }

    private func pasteImage(from pb: NSPasteboard) -> Bool {
        guard features.contains(.attachments) else { return false }
        // Files copied in Finder: pictures as pictures, anything else as an attached file.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty, urls.contains(where: { AttachmentImporter.isImageFile($0) || AttachmentImporter.isAttachable($0) }) {
            for md in AttachmentImporter.importFiles(urls, document: document) { insertMarkdown(md, ownLine: true) }
            return true
        }
        // Text wins over images when both are present (e.g. a web selection).
        if pb.string(forType: .string) == nil, let image = NSImage(pasteboard: pb) {
            if let md = AttachmentImporter.importImage(image, document: document) { insertMarkdown(md, ownLine: true) }
            return true
        }
        return false
    }

    // `insertMarkdown(_:ownLine:)` is the shared one in MarkdownCommands.swift.

    /// A paste with a picture or card selected goes on a new line under it: the caret is moved
    /// there first, so the toolkit's own plain-text paste lands right too.
    private func stepOffBlock() {
        guard blockUnderCaret != nil else { return }
        let caret = selectedRange()
        guard replace(caret, with: "\n") else { return }
        setSelectedRange(NSRange(location: caret.location + 1, length: 0))
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if droppableFileURLs(sender) != nil { return .copy }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if droppableFileURLs(sender) != nil { return .copy }
        return super.draggingUpdated(sender)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let urls = droppableFileURLs(sender) {
            let point = convert(sender.draggingLocation, from: nil)
            setSelectedRange(NSRange(location: characterIndexForInsertion(at: point), length: 0))
            for md in AttachmentImporter.importFiles(urls, document: document) { insertMarkdown(md, ownLine: true) }
            return true
        }
        if features.contains(.attachments), let image = NSImage(pasteboard: sender.draggingPasteboard) {
            if let md = AttachmentImporter.importImage(image, document: document) { insertMarkdown(md, ownLine: true) }
            return true
        }
        return super.performDragOperation(sender)
    }

    /// Files dragged in from Finder or Mail: pictures, and anything else to attach (a plain
    /// folder is not taken; a drag of folders alone is left to the text view).
    private func droppableFileURLs(_ sender: NSDraggingInfo) -> [URL]? {
        guard features.contains(.attachments) else { return nil }
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.contains(where: { AttachmentImporter.isImageFile($0) || AttachmentImporter.isAttachable($0) }) else { return nil }
        return urls
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        drawsBackground = false
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = true
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = [.width]
        applyPalette()
    }

    func applyPalette() {
        // Plain-text views paint with these, not with storage attributes.
        textColor = palette.ink
        font = palette.body
        insertionPointColor = palette.ink
        selectedTextAttributes = [.backgroundColor: palette.selection]
        linkTextAttributes = [.foregroundColor: palette.accent, .underlineStyle: NSUnderlineStyle.single.rawValue,
                              .underlineColor: palette.accent.withAlphaComponent(0.5), .cursor: NSCursor.pointingHand]
        typingAttributes = palette.baseAttributes
        updateTopInset()
        needsDisplay = true
    }

    /// Re-apply all display attributes (after a palette change).
    func restyleAll() {
        styler.palette = palette
        styler.restyleAll()
    }

    // MARK: Copying a picture

    /// ⌘C with a picture selected (clicked) copies the picture, not the text.
    public override func copy(_ sender: Any?) {
        if overlays.copySelectedImage() { return }
        super.copy(sender)
    }

    /// Format ▸ Mark Up Picture (⇧⌘A): the system's Markup editor over the picture the caret
    /// rests on; a beep when it rests on none.
    @objc func markUpPicture(_ sender: Any?) {
        if !overlays.markUpSelectedImage() { NSSound.beep() }
    }

    /// Format ▸ Attach File… (⌥⌘A): files chosen in a panel are copied into the note's
    /// attachments and each given a line at the caret, a picture as a picture, anything else
    /// as its first page or icon (`AttachmentImporter.importFiles`).
    @objc func attachFile(_ sender: Any?) {
        guard isEditable, features.contains(.attachments), let window else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "Attach"
        panel.message = "Choose files to attach to this note. They are copied; the originals stay where they are."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, !panel.urls.isEmpty else { return }
            window.makeFirstResponder(self)
            self.stepOffBlock()
            for md in AttachmentImporter.importFiles(panel.urls, document: self.document) { self.insertMarkdown(md, ownLine: true) }
        }
    }

    // A picture or link card selected, under or over the caret goes whole (`deleteCollapsedNeighbour`);
    // ⌫ just after a line's marker takes the marker off (`backspaceOnMarker`).
    public override func deleteBackward(_ sender: Any?) {
        if deleteCollapsedNeighbour(backward: true) { return }
        if backspaceOnMarker() { return }
        super.deleteBackward(sender)
    }

    public override func deleteForward(_ sender: Any?) {
        if deleteCollapsedNeighbour(backward: false) { return }
        super.deleteForward(sender)
    }

    // MARK: Clicks

    /// Clicking a task's checkbox cycles its status; clicks on links open them.
    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, let heading = foldControl(at: point) {
            toggleFold(heading: heading)
            needsDisplay = true
            return
        }
        let index = characterIndexForInsertion(at: point)
        if event.clickCount == 1, let line = styler.blockMap.line(at: index), case .task = line.kind,
           let parsed = TaskLineParser.parse(line.text) {
            let markRange = NSRange(location: line.range.location + parsed.markOffset - 1, length: 3)
            if NSLocationInRange(index, NSRange(location: markRange.location, length: markRange.length + 1)),
               let replaced = TaskLineParser.replacingStatus(in: line.text, with: parsed.status.next),
               shouldChangeText(in: line.range, replacementString: replaced) {
                // A task ticked done goes up in a little cloud of smoke.
                if parsed.status.next == .completed { Poof.play(in: self, at: point) }
                textStorage?.replaceCharacters(in: line.range, with: replaced)
                didChangeText()
                return
            }
        }
        super.mouseDown(with: event)
    }

    /// The context menu on a `<url>` line leads with Show as Preview Card, the way back from
    /// a card's Show as Text.
    public override func menu(for event: NSEvent) -> NSMenu? {
        let standard = super.menu(for: event)
        let point = convert(event.locationInWindow, from: nil)
        guard features.contains(.linkPreviews), let line = styler.blockMap.line(at: characterIndexForInsertion(at: point)),
              LinkLine.autolink(line.text) != nil else { return standard }
        let menu = standard ?? NSMenu()
        let item = NSMenuItem(title: "Show as Preview Card", action: #selector(showAsCard(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = line.index
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func showAsCard(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        showLinkAsCard(line: index)
    }

    // MARK: Ruling and the other decorations

    /// Ruling, backdrops, quote bars, the task-mark tint and the fold chevrons go
    /// before the text: TextKit leaves the context clipped to the text container,
    /// and the chevrons sit in the margin outside it. The bullets go after it, over
    /// the `-` they stand for.
    public override func draw(_ dirtyRect: NSRect) {
        let ctx = NSGraphicsContext.current?.cgContext
        let decorator = EditorDecorations(geometry: self)
        if let ctx { decorator.drawUnderText(in: ctx, rect: dirtyRect) }
        super.draw(dirtyRect)
        if let ctx { decorator.drawOverText(in: ctx, rect: dirtyRect) }
    }

    /// Redraw whole line bands (margin included) for lines whose look changed
    /// with the selection: bullets and chevrons are ours, not TextKit's.
    func invalidate(lines: Set<Int>) {
        let map = styler.blockMap
        for i in lines where i < map.lines.count {
            var r = fragmentRect(for: map.lines[i].range)
            if r == nil, i > 0, let above = fragmentRect(for: map.lines[i - 1].range) {
                // The empty last line of a note ending in a newline has no fragment of its own:
                // TextKit keeps it inside the paragraph above, so that paragraph's frame holds its
                // band (an ended list's dot stayed there, 0.24.1), a pitch added to be sure.
                r = NSRect(x: above.minX, y: above.minY, width: above.width, height: above.height + palette.pitch)
            }
            guard let r else { continue }
            setNeedsDisplay(NSRect(x: 0, y: r.minY - 2, width: bounds.width, height: r.height + 4))
        }
    }

    // MARK: Decorations

    /// The backdrops visible at the last layout pass: layout() redraws only when they change.
    private var laidOutDecorations: [EditorDecorations.Decoration] = []
    private var laidOutSize: NSSize = .zero
}

/// The page's drawing lives in `EditorDecorations`; it reads the layout and the
/// hover state through this.
extension MarkdownTextView: DecorationGeometry {
    var textOrigin: CGPoint { CGPoint(x: textContainerInset.width, y: textContainerInset.height) }
    var viewWidth: CGFloat { bounds.width }
}

extension MarkdownTextView: StylerHost {
    var selectedCharacterRanges: [NSRange] { selectedRanges.map(\.rangeValue) }
}

#endif
