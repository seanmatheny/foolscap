#if canImport(UIKit) && !canImport(AppKit)
import UIKit
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FoolscapCore
import FoolscapStore
import FoolscapUI

/// The phone's editor: a TextKit 2 `UITextView` over the document's storage, the
/// twin of the Mac's `MarkdownTextView`. The styler, the page drawing
/// (`EditorDecorations`) and the editing commands (`MarkdownEditing`) are the
/// shared ones; here is UIKit's share: the view, the two drawing layers under and
/// over the text, the header and footer, touches, and the bar above the keyboard.
public final class MarkdownTextView: UITextView {
    var palette: EditorPalette
    let styler: MarkdownStyler
    let document: NoteDocument
    let features: EditorFeatures
    /// The pictures and link cards laid under their lines (shared with the Mac).
    private(set) lazy var overlays = OverlayController(textView: self)
    /// Room kept clear at the top and bottom of the content (the status bar and the home
    /// indicator in page mode, the view running under both), set by the editor wrapper.
    var outerInsets = UIEdgeInsets.zero {
        didSet { if outerInsets != oldValue { updateTopInset(); setNeedsLayout() } }
    }
    /// Known tags for `#` completion, most used first (set by the editor wrapper).
    var knownTags: () -> [String] = { [] }
    /// Folding: the "n lines" pills drawn after folded headings (for taps). A phone
    /// has no pointer, so nothing is ever hovered.
    var foldPills: [Int: CGRect] = [:]
    var hoverHeading: Int?
    var hoverTaskMark: Int?
    /// The tag list and the Format buttons shown above the keyboard.
    let accessory = EditorAccessoryModel()
    private var accessoryHost: UIHostingController<EditorAccessoryBar>?
    private var completionScheduled = false
    /// The last word accepted (or dismissed) from the tag list, so the list does
    /// not pop straight back up over it.
    private var lastCompletion: (location: Int, word: String)?
    /// The `#tag` the open list would replace.
    private var popupPartial: TagCompletion.Partial?
    private var syncingOverlays = false
    /// Set while the selection is being corrected or a replacement made, so the
    /// selection hook does not run on its own doing.
    private var settingSelection = false
    private var lastCaret = 0
    /// The selection as it last stood: one that grows into a table is judged by where it began.
    private var lastSelection = NSRange(location: 0, length: 0)
    /// The page's own drawing: ruling, backdrops, quote bars and fold controls go
    /// under the text (TextKit 2 draws it in subviews of its own, so a layer of
    /// ours below them is the only way under); the bullets go over it.
    private let underlay = DecorationView()
    private let overlay = DecorationView()

    public init(document: NoteDocument, palette: EditorPalette, features: EditorFeatures = .all) {
        self.palette = palette
        self.document = document
        self.features = features
        self.styler = MarkdownStyler(palette: palette)
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = document.textStorage
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        // A container owned by an NSTextLayoutManager makes this a TextKit 2 view;
        // `layoutManager` must never be read, or it falls back to TextKit 1.
        super.init(frame: .zero, textContainer: container)
        configure()
        styler.onStyled = { [weak self] in self?.overlaysChanged() }
        styler.host = self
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
            self.setNeedsDisplayDecorations()
            self.foldsLaidOut(fromLine: firstLine)
        }
        styler.attach(to: document.textStorage)
        underlay.draws = { [weak self] ctx, rect in
            guard let self else { return }
            EditorDecorations(geometry: self).drawUnderText(in: ctx, rect: rect)
        }
        overlay.draws = { [weak self] ctx, rect in
            guard let self else { return }
            EditorDecorations(geometry: self).drawOverText(in: ctx, rect: rect)
        }
        insertSubview(underlay, at: 0)
        addSubview(overlay)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)
        installAccessoryBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        backgroundColor = .clear
        isScrollEnabled = true
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        keyboardDismissMode = .interactive
        allowsEditingTextAttributes = false
        autocorrectionType = .no
        autocapitalizationType = .sentences
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        spellCheckingType = features.contains(.textChecking) ? .yes : .no
        // The system find bar (⌘F on a hardware keyboard, the bar's magnifier otherwise).
        isFindInteractionEnabled = true
        applyPalette()
    }

    func applyPalette() {
        textColor = palette.ink
        font = palette.body
        tintColor = palette.ink
        linkTextAttributes = [.foregroundColor: palette.accent, .underlineStyle: NSUnderlineStyle.single.rawValue,
                              .underlineColor: palette.accent.withAlphaComponent(0.5)]
        typingAttributes = palette.baseAttributes
        accessory.theme = palette.theme
        updateTopInset()
        setNeedsDisplayDecorations()
    }

    /// Re-apply all display attributes (after a palette change).
    func restyleAll() {
        styler.palette = palette
        styler.restyleAll()
    }

    // MARK: Hooks from the delegate

    /// Called after every edit, as the Mac's `didChangeText`.
    func textDidChange() {
        // The decoration layers are redrawn whole after each style pass (`overlaysChanged`);
        // the Mac view redraws the edited bands from this set, so it is drained here too.
        invalidate(lines: styler.takeEditedLines())
        scheduleTagListUpdate(open: true)
    }

    /// A caret never lands inside a folded section and rests on a picture or card line only
    /// at its end, where the block shows selected (`restingCaret`).
    func selectionDidChange() {
        guard !settingSelection else { return }
        let selection = selectedRange
        if selection.length == 0 {
            let resting = restingCaret(selection.location, lastCaret: lastCaret)
            if resting != selection.location {
                settingSelection = true
                selectedRange = NSRange(location: resting, length: 0)
                settingSelection = false
            }
            lastCaret = resting
        } else {
            // A selection keeps to one cell of a table, or takes the table whole.
            let resting = restingSelection(selection, previous: lastSelection)
            if resting != selection {
                settingSelection = true
                selectedRange = resting
                settingSelection = false
            }
        }
        lastSelection = selectedRange
        overlays.selectionChanged()
        let inTable = tableCellUnderCaret != nil
        if accessory.inTable != inTable { accessory.inTable = inTable }
        invalidate(lines: styler.selectionChanged())
        scheduleTagListUpdate(open: false)
    }

    /// Return on the note's last line: once the new line is laid out, scroll its caret into
    /// view (half a line under it too), which the text view's own scroll fell short of.
    private func revealCaretAfterReturn() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isFirstResponder, let end = self.selectedTextRange?.end else { return }
            self.layoutIfNeeded()
            var caret = self.caretRect(for: end)
            guard !caret.isNull, !caret.isInfinite else { return }
            caret.size.height += self.palette.pitch / 2
            self.scrollRectToVisible(caret, animated: false)
        }
    }

    /// Set while `replace` runs, since the text view consults the delegate for its own
    /// insertions too: those are ours already, and must not be caught again.
    private var replacing = false

    /// Return and Tab from the keyboard, before the text view inserts them: a Return
    /// accepts the highlighted tag, else continues a list; a Tab indents one.
    func shouldChange(in range: NSRange, replacement text: String) -> Bool {
        if replacing { return true }
        // The one net under every edit: inside a table, text changes only within a cell or by
        // whole lines (`tableAllowsEdit`), so no key can cut a pipe.
        if !tableAllowsEdit(range, replacement: text) { return false }
        let typing = range.length == 0 && range == selectedRange && markedTextRange == nil
        if selectionIsInTable, markedTextRange == nil, accessory.tags.tags.isEmpty {
            // Return goes down a row (a new one from the last), Tab across; a `|` is escaped.
            if text == "\n" { revealCaretAfterReturn(); _ = tableReturn(); return false }
            if text == "\t" { _ = tableTab(forward: true); return false }
            if range == selectedRange, tableTyped(text) { return false }
        }
        if text == "\n" {
            // A line made at the note's end is not laid out yet when the text view scrolls
            // for it: bring it into view a turn later.
            revealCaretAfterReturn()
            if !accessory.tags.tags.isEmpty, let tag = accessory.tags.selectedTag {
                acceptTag(tag)
                return false
            }
            if range.length == 0, range == selectedRange, returnPressed() { return false }
        }
        // Text typed with a picture or card selected goes on a new line under it.
        if typing, !text.isEmpty, typedOnBlock(text) { return false }
        if text == "\t", range.length == 0, range == selectedRange, indentListLines(by: 1) { return false }
        // A space after `[]` at a line's start makes a task.
        if text == " ", typing, spacePressed() { return false }
        // The mark that completes a block's closing fence leaves the block; the dash that
        // completes a rule goes under it.
        if typing, fenceMarkTyped(text) { return false }
        if typing, ruleMarkTyped(text) { return false }
        if text.isEmpty, range.length == 1, selectedRange.length == 0 {
            // ⌫: a selected picture or card, or the one above the caret's line, goes whole;
            // just after a line's marker, the marker goes.
            if range.location + 1 == selectedRange.location {
                if deleteCollapsedNeighbour(backward: true) { return false }
                if backspaceOnMarker() { return false }
            }
            // ⌦ (a hardware keyboard): the selected block, or the one under the caret's line.
            if range.location == selectedRange.location, deleteCollapsedNeighbour(backward: false) { return false }
        }
        return true
    }

    public override func resignFirstResponder() -> Bool {
        hideTagList()
        return super.resignFirstResponder()
    }

    // MARK: Tag completion

    /// Re-check after the edit or selection change has settled (the styler and
    /// UIKit are still mid-update when these hooks run).
    private func scheduleTagListUpdate(open: Bool) {
        guard !completionScheduled, open || !accessory.tags.tags.isEmpty else { return }
        completionScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.completionScheduled = false
            self?.updateTagList(open: open)
        }
    }

    /// Offer, refresh or clear the list for the tag at the caret; `open` is false
    /// for caret moves, which only keep an open list up to date.
    private func updateTagList(open: Bool) {
        guard isFirstResponder, selectedRange.length == 0, markedTextRange == nil,
              open || !accessory.tags.tags.isEmpty,
              let partial = TagCompletion.partial(in: text, caret: selectedRange.location) else { hideTagList(); return }
        let ns = markdownText
        if partial.text.isEmpty {
            let lineStart = ns.lineRange(for: NSRange(location: partial.range.location, length: 0)).location
            if partial.range.location == lineStart { hideTagList(); return }
        }
        let word = ns.substring(with: partial.range)
        if let last = lastCompletion, last.location == partial.range.location, last.word == word { hideTagList(); return }
        let matches = TagCompletion.matches(for: partial.text, in: knownTags())
        guard !matches.isEmpty else { hideTagList(); return }
        popupPartial = partial
        accessory.tags.offer(matches, theme: palette.theme) { [weak self] tag in self?.acceptTag(tag) }
    }

    private func hideTagList() {
        popupPartial = nil
        if !accessory.tags.tags.isEmpty { accessory.tags.tags = [] }
    }

    private func acceptTag(_ tag: String) {
        guard let partial = popupPartial else { return }
        let word = "#" + tag
        lastCompletion = (partial.range.location, word)
        hideTagList()
        replace(partial.range, with: word)
        markdownSelection = NSRange(location: partial.range.location + (word as NSString).length, length: 0)
    }

    // MARK: The bar above the keyboard

    private func installAccessoryBar() {
        accessory.theme = palette.theme
        accessory.onCommand = { [weak self] command in self?.perform(command) }
        accessory.onTableStep = { [weak self] forward in _ = self?.tableTab(forward: forward) }
        if features.contains(.attachments) {
            accessory.onPickPhoto = { [weak self] in self?.pickPhoto() }
            accessory.onPickFile = { [weak self] in self?.attachFile(nil) }
        }
        accessory.onFind = { [weak self] in self?.findInteraction?.presentFindNavigator(showingReplace: false) }
        let host = UIHostingController(rootView: EditorAccessoryBar(model: accessory))
        host.view.backgroundColor = .clear
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: EditorAccessoryBar.height)
        host.view.autoresizingMask = [.flexibleWidth]
        accessoryHost = host
        inputAccessoryView = host.view
    }

    /// A Format command from the bar, to the same methods the Mac's menu reaches.
    func perform(_ command: EditorCommand) {
        _ = perform(command.selector, with: nil)
    }

    // MARK: Header

    /// A view laid under the note's opening heading (today's Today-status tasks), in
    /// space the styler reserves below that line, so it sits on the ruling and
    /// scrolls with the note. The text storage is untouched.
    var headerView: UIView? {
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

    /// Without a heading to sit under, the header takes whole lines above the text;
    /// the footer's room is a line under the text, the footer, and a line more.
    private func updateTopInset() {
        let top = palette.pitch * EditorMetrics.topLines + (headerAnchor == nil ? headerReservation : 0) + outerInsets.top
        // A table whose last row is the note's last line has no paragraph spacing to stand in.
        let bottom = (footerReservation > 0 ? palette.pitch * 2 + footerReservation : palette.pitch) + outerInsets.bottom
            + overlays.trailingTableRoom
        let insets = UIEdgeInsets(top: top, left: EditorMetrics.leftInset, bottom: bottom, right: EditorMetrics.rightInset)
        if textContainerInset != insets { textContainerInset = insets }
        let bars = UIEdgeInsets(top: outerInsets.top, left: 0, bottom: outerInsets.bottom, right: 0)
        if verticalScrollIndicatorInsets != bars { verticalScrollIndicatorInsets = bars }
    }

    /// Under its line, moved down as the Tasks tab's rows are so each row sits on a rule.
    private func positionHeader() {
        guard let headerView else { return }
        var top = palette.pitch * EditorMetrics.topLines
        if let anchor = headerAnchor, let bottom = lineBottom(for: styler.blockMap.lines[anchor].range) { top = bottom }
        let width = max(120, bounds.width - EditorMetrics.leftInset - EditorMetrics.headerRightInset)
        headerView.frame = CGRect(x: EditorMetrics.leftInset, y: top + PageRuling.rowShift(palette),
                                  width: width, height: max(1, headerHeight))
    }

    // MARK: Footer

    /// A view laid after the note's last line (the day's handwritten Scribe pages).
    var footerView: UIView? {
        didSet {
            guard footerView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let footerView { addSubview(footerView) }
            updateTopInset()
            setNeedsLayout()
        }
    }

    var footerHeight: CGFloat = 0 {
        didSet { if footerHeight != oldValue { updateTopInset(); setNeedsLayout() } }
    }

    var footerReservation: CGFloat {
        guard footerView != nil, footerHeight > 0 else { return 0 }
        return ceil(footerHeight / palette.pitch - 0.01) * palette.pitch
    }

    /// Where the text ends, including the empty last line.
    var textBottom: CGFloat {
        (textLayoutManager?.usageBoundsForTextContainer.maxY ?? 0) + textContainerInset.top + overlays.trailingTableRoom
    }

    private func positionFooter() {
        guard let footerView else { return }
        let width = max(120, bounds.width - EditorMetrics.leftInset - EditorMetrics.headerRightInset)
        footerView.frame = CGRect(x: EditorMetrics.leftInset, y: textBottom + palette.pitch + PageRuling.rowShift(palette),
                                  width: width, height: max(1, footerHeight))
    }

    /// The Mac's Format ▸ Mark Up Picture, for a hardware keyboard or a caller with the
    /// command: Quick Look's Markup over the picture the caret rests on.
    @objc func markUpPicture(_ sender: Any?) {
        _ = overlays.markUpSelectedImage()
    }

    /// The Mac's Format ▸ Attach File…, and the bar's paperclip: the Files picker, any kind of
    /// file, several at once; each is copied into the note's attachments and given a line at
    /// the caret (a picture as a picture, anything else as its first page or icon).
    @objc func attachFile(_ sender: Any?) {
        guard isEditable, features.contains(.attachments) else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        var presenter = window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        presenter?.present(picker, animated: true)
    }

    // MARK: Pictures from the photo library

    /// The bar's photo button: the system picker, presented over the page; the picked
    /// image's own bytes go to `Attachments/` and its line is inserted at the caret.
    private func pickPhoto() {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        var presenter = window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        presenter?.present(picker, animated: true)
    }

    /// Image data from the pasteboard, under the first image type each item carries.
    private func pastedImageData(_ pb: UIPasteboard) -> [Data] {
        var out: [Data] = []
        for (i, item) in pb.items.enumerated() {
            guard let type = item.keys.compactMap({ UTType($0) }).first(where: { $0.conforms(to: .image) }),
                  let data = pb.data(forPasteboardType: type.identifier, inItemSet: IndexSet(integer: i))?.first else { continue }
            out.append(data)
        }
        return out
    }

    // MARK: Paste

    /// Paste offers itself for a copied picture too (the text view alone only asks for text).
    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), features.contains(.attachments), UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    /// As the Mac's: a picture goes to `Attachments/` and its line is inserted; a bare web
    /// address links the selection or takes a line of its own (for a card); text wins
    /// over a picture when both are on the pasteboard.
    public override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        // With a picture or card selected, the paste goes on a new line under it.
        if blockUnderCaret != nil {
            let caret = selectedRange
            replace(caret, with: "\n")
            markdownSelection = NSRange(location: caret.location + 1, length: 0)
        }
        if features.contains(.attachments), !pb.hasStrings, pb.hasImages {
            let lines = pastedImageData(pb).compactMap { AttachmentImporter.importImageData($0, document: document) }
            if lines.isEmpty, let image = pb.image, let md = AttachmentImporter.importImage(image, document: document) {
                insertMarkdown(md, ownLine: true)
            }
            for md in lines { insertMarkdown(md, ownLine: true) }
            return
        }
        // Into a cell: as one line, its pipes escaped (`insertMarkdown`).
        if selectionIsInTable {
            if let text = pb.string { insertMarkdown(text.trimmingCharacters(in: .newlines), ownLine: false) }
            return
        }
        if features.contains(.linkPreviews), let s = pb.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme), !s.contains(" ") {
            if selectedRange.length > 0 {
                insertMarkdown("[\(markdownText.substring(with: selectedRange))](\(s))", ownLine: false)
            } else {
                insertMarkdown(s, ownLine: true)
            }
            return
        }
        super.paste(sender)
    }

    // MARK: Overlays

    /// An overlay's size changed or it went away.
    func refreshOverlays() { overlaysChanged() }

    /// The pictures and cards, and the header's room under the opening heading, are
    /// reserved as paragraph spacing by the styler; the controller places the views.
    private func overlaysChanged() {
        guard !syncingOverlays else { return }
        syncingOverlays = true
        defer { syncingOverlays = false }
        updateTopInset()
        let before = styler.overlayHeights
        let room = overlays.trailingTableRoom
        let synced = overlays.sync(map: styler.blockMap)
        if overlays.trailingTableRoom != room { updateTopInset() }
        if synced {
            // Lines moved: the selected block follows the caret, not its old line number.
            overlays.select(line: blockUnderCaret?.index)
            let heights = styler.overlayHeights
            let changed = Set(before.keys).union(heights.keys).filter { before[$0] != heights[$0] }
            if !changed.isEmpty {
                styler.restyle(lines: Array(changed))
                if let first = changed.min() {
                    // Not from inside the storage's edit processing (a pasted picture): TextKit 2's
                    // content storage hears of the characters only after the styler's callback
                    // returns, and a viewport laid out before that throws on the next layout pass
                    // (the Mac's paste crash of 2026-10-26). Lay out once the edit is through.
                    if styler.isProcessingEdit {
                        DispatchQueue.main.async { [weak self] in self?.relayout(fromLine: first) }
                    } else {
                        relayout(fromLine: first)
                    }
                }
            }
        }
        setNeedsLayout()
        setNeedsDisplayDecorations()
    }

    /// A paragraph that grew moves every line after it; TextKit 2 relays the edited paragraph
    /// alone, so lay out again from there to the end. Never from inside the storage's edit
    /// processing: see `overlaysChanged`.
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
        setNeedsLayout()
        setNeedsDisplayDecorations()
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

    public override func layoutSubviews() {
        super.layoutSubviews()
        // The drawing layers cover the visible part of the note and a screen above and
        // below it, moved along as the note scrolls, so no bitmap the length of the
        // note is ever held; they stay under and over TextKit's own views.
        let visible = CGRect(origin: contentOffset, size: bounds.size)
        let wanted = visible.insetBy(dx: 0, dy: -bounds.height)
        for layer in [underlay, overlay] where !layer.frame.contains(visible) || layer.frame.width != visible.width {
            layer.frame = wanted
            layer.setNeedsDisplay()
        }
        if subviews.first !== underlay { sendSubviewToBack(underlay) }
        if subviews.last !== overlay { bringSubviewToFront(overlay) }
        positionHeader()
        positionFooter()
        if overlays.reposition() {
            // Width changed: reserve new heights on the next turn of the run loop.
            DispatchQueue.main.async { [weak self] in self?.overlaysChanged() }
        }
    }

    // MARK: Taps

    /// A tap on a task's checkbox cycles its status; one on a fold chevron or pill
    /// toggles the fold. The text view's own tap still runs (it places the caret), so
    /// the selection is put back and a keyboard the tap would have raised is not.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        // A picture or card takes its own taps; one on the text moves the caret, which lets a selected picture go.
        if overlays.overlayView(at: point) != nil { return }
        // A tap on a table puts the caret in the cell under the finger (the text view's own tap
        // goes by `closestPosition`, which answers the same; this also fills out a short row).
        if let place = overlays.tablePlace(at: point) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let offset = place.offset, offset <= self.markdownText.length {
                    if self.selectedRange != NSRange(location: offset, length: 0), self.selectedRange.length == 0 {
                        self.markdownSelection = NSRange(location: offset, length: 0)
                    }
                } else if self.isEditable {
                    self.placeCaret(inTableAt: place.first, row: place.row, column: place.column)
                }
            }
            return
        }
        let wasEditing = isFirstResponder
        let selection = selectedRange
        if let heading = foldControl(at: point) {
            toggleFold(heading: heading)
            setNeedsDisplayDecorations()
            restore(selection: selection, editing: wasEditing)
            return
        }
        if let hit = taskMarkRange(at: point) {
            let line = styler.blockMap.lines[hit.line]
            if let parsed = TaskLineParser.parse(line.text),
               let replaced = TaskLineParser.replacingStatus(in: line.text, with: parsed.status.next) {
                // A task ticked done goes up in a little cloud of smoke.
                if parsed.status.next == .completed { Poof.play(in: self, at: point) }
                replace(line.range, with: replaced)
                restore(selection: selection, editing: wasEditing)
            }
        }
    }

    private func restore(selection: NSRange, editing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if selection.location + selection.length <= self.markdownText.length { self.selectedRange = selection }
            if !editing { _ = self.resignFirstResponder() }
        }
    }

    /// The character offset nearest `point` (in the view's coordinates).
    func characterIndex(at point: CGPoint) -> Int {
        guard let position = closestPosition(to: point) else { return markdownText.length }
        return offset(from: beginningOfDocument, to: position)
    }

    /// The `[ ]` of a task line, as a character range, when the point is on it.
    func taskMarkRange(at point: CGPoint) -> (line: Int, range: NSRange)? {
        let index = characterIndex(at: point)
        guard let line = styler.blockMap.line(at: index), case .task = line.kind, !styler.isHidden(line: line.index),
              let parsed = TaskLineParser.parse(line.text) else { return nil }
        let range = NSRange(location: line.range.location + parsed.markOffset - 1, length: 3)
        guard let rect = characterRect(for: range), rect.insetBy(dx: -8, dy: -4).contains(point) else { return nil }
        return (line.index, range)
    }

    // MARK: Folding

    /// The heading whose chevron or "n lines" pill is under `point`, if any.
    func foldControl(at point: CGPoint) -> Int? {
        for (index, rect) in foldPills where rect.insetBy(dx: -6, dy: -6).contains(point) { return index }
        let zone = (EditorMetrics.leftInset - EditorMetrics.marginRuleOffset - 6)...(EditorMetrics.leftInset - 2)
        guard zone.contains(point.x) else { return nil }
        let index = characterIndex(at: CGPoint(x: EditorMetrics.leftInset + 2, y: point.y))
        guard let line = styler.blockMap.line(at: index), case .heading = line.kind,
              styler.foldEnd(afterHeading: line.index) > line.index + 1,
              let rect = fragmentRect(for: line.range), rect.minY <= point.y, point.y < rect.minY + palette.pitch else { return nil }
        return line.index
    }

    /// Fold or unfold the section under a heading; a caret left inside goes to the heading's end.
    func setFold(_ folded: Bool, heading index: Int) {
        guard styler.isFolded(heading: index) != folded else { return }
        styler.setFolded(folded, heading: index)
        caretOutOfHiddenText(preferring: index)
    }

    func toggleFold(heading index: Int) { setFold(!styler.isFolded(heading: index), heading: index) }

    /// After a fold, a caret that was in the section moves to the end of its heading.
    private func caretOutOfHiddenText(preferring heading: Int?) {
        let caret = selectedRange
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location), styler.isHidden(line: line.index) else { return }
        var index = heading ?? line.index
        while index > 0, styler.isHidden(line: index) { index -= 1 }
        let h = styler.blockMap.lines[index].range
        markdownSelection = NSRange(location: h.location + h.length, length: 0)
    }

    /// The heading the caret's line belongs to: the line itself when it is one, else the nearest above.
    private func headingForCaret() -> Int? {
        guard let line = styler.blockMap.line(at: selectedRange.location) else { return nil }
        var i = line.index
        while i >= 0 {
            if case .heading = styler.blockMap.lines[i].kind { return i }
            i -= 1
        }
        return nil
    }

    @objc func foldSection(_ sender: Any?) {
        guard let h = headingForCaret(), styler.foldEnd(afterHeading: h) > h + 1 else { return }
        setFold(true, heading: h)
        setNeedsDisplayDecorations()
    }

    @objc func unfoldSection(_ sender: Any?) {
        guard var i = headingForCaret() else { return }
        // The caret's own heading, or the nearest folded one above it.
        while i >= 0 {
            if styler.isFolded(heading: i) { setFold(false, heading: i); setNeedsDisplayDecorations(); return }
            i -= 1
        }
    }

    @objc func foldAllSections(_ sender: Any?) {
        styler.setAllFolded(true)
        caretOutOfHiddenText(preferring: nil)
        setNeedsDisplayDecorations()
    }

    @objc func unfoldAllSections(_ sender: Any?) {
        styler.setAllFolded(false)
        setNeedsDisplayDecorations()
    }

    // MARK: The Format commands

    @objc func toggleBold(_ sender: Any?) { toggleInline("**") }
    @objc func toggleItalic(_ sender: Any?) { toggleInline("*") }
    @objc func toggleStrikethrough(_ sender: Any?) { toggleInline("~~") }
    @objc func toggleHighlight(_ sender: Any?) { toggleInline("==") }
    @objc func toggleInlineCode(_ sender: Any?) { toggleInline("`") }
    @objc func insertLink(_ sender: Any?) { insertLinkMarkdown() }
    @objc func heading1(_ sender: Any?) { setHeading(level: 1) }
    @objc func heading2(_ sender: Any?) { setHeading(level: 2) }
    @objc func heading3(_ sender: Any?) { setHeading(level: 3) }
    @objc func heading4(_ sender: Any?) { setHeading(level: 4) }
    @objc func heading5(_ sender: Any?) { setHeading(level: 5) }
    @objc func heading6(_ sender: Any?) { setHeading(level: 6) }
    @objc func toggleBulletList(_ sender: Any?) { setPrefix(.bullet("-")) }
    @objc func toggleNumberedList(_ sender: Any?) { setPrefix(.numbered(1, ".")) }
    @objc func toggleTask(_ sender: Any?) { setPrefix(.task(bullet: "-", status: .notStarted)) }
    @objc func toggleQuote(_ sender: Any?) { setPrefix(.quote) }
    /// In a table this is a new row under the caret's (the Mac's ⌘↩); elsewhere it ticks the task.
    @objc func toggleTaskDone(_ sender: Any?) { if !tableAddRow(above: false) { toggleTaskDoneLines() } }
    @objc func toggleCodeBlock(_ sender: Any?) { toggleCodeBlockLines() }
    @objc func insertHorizontalRule(_ sender: Any?) { insertMarkdown("---", ownLine: true) }

    // MARK: Tables

    /// The grid drawn over a table's lines (`OverlayController.syncTables`): above the page's
    /// ruling, under the text view's own views, so the system's caret and selection show over it.
    func addTableGrid(_ grid: TableGridView) { insertSubview(grid, aboveSubview: underlay) }

    private func textOffset(_ position: UITextPosition) -> Int { offset(from: beginningOfDocument, to: position) }

    /// In a table the caret stands in the grid's cell, not in the hidden line its character is
    /// written on.
    public override func caretRect(for position: UITextPosition) -> CGRect {
        if let bar = overlays.gridCaretRect(for: textOffset(position)) { return bar }
        let rect = super.caretRect(for: position)
        // Resting on a picture, card or attached file, the caret would be a speck on the block's
        // 1 pt line: the block's outline says where it is, so the caret has no size there.
        if let block = blockUnderCaret, textOffset(position) == block.range.location + block.range.length {
            return CGRect(origin: rect.origin, size: CGSize(width: 0, height: 0))
        }
        return rect
    }

    public override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        let start = textOffset(range.start), end = textOffset(range.end)
        if end > start, let rects = overlays.gridSelectionRects(for: NSRange(location: start, length: end - start)), !rects.isEmpty {
            return rects.enumerated().map { GridSelectionRect(rect: $1, first: $0 == 0, last: $0 == rects.count - 1) }
        }
        return super.selectionRects(for: range)
    }

    public override func firstRect(for range: UITextRange) -> CGRect {
        if let bar = overlays.gridCaretRect(for: textOffset(range.start)) { return bar }
        return super.firstRect(for: range)
    }

    /// A touch on a table means the place in the cell under it.
    public override func closestPosition(to point: CGPoint) -> UITextPosition? {
        if let offset = overlays.tablePlace(at: point)?.offset, let position = position(from: beginningOfDocument, offset: offset) {
            return position
        }
        return super.closestPosition(to: point)
    }

    // MARK: Drawing

    /// Redraw whole line bands (margin included) for lines whose look changed
    /// with the selection: bullets and chevrons are ours, not TextKit's.
    func invalidate(lines: Set<Int>) {
        let map = styler.blockMap
        for i in lines where i < map.lines.count {
            guard let r = fragmentRect(for: map.lines[i].range) else { continue }
            setNeedsDisplayDecorations(CGRect(x: 0, y: r.minY - 2, width: bounds.width, height: r.height + 4))
        }
    }

    /// Redraw the page's own drawing, everywhere or within `rect` (view coordinates).
    func setNeedsDisplayDecorations(_ rect: CGRect? = nil) {
        for layer in [underlay, overlay] {
            if let rect { layer.setNeedsDisplay(rect.offsetBy(dx: -layer.frame.origin.x, dy: -layer.frame.origin.y)) }
            else { layer.setNeedsDisplay() }
        }
    }
}

/// One layer of the page's own drawing, drawn in text-view coordinates whatever
/// its own frame is.
final class DecorationView: UIView {
    var draws: ((CGContext, CGRect) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.translateBy(x: -frame.origin.x, y: -frame.origin.y)
        draws?(ctx, rect.offsetBy(dx: frame.origin.x, dy: frame.origin.y))
    }
}

/// The page's drawing lives in `EditorDecorations`; it reads the layout through this.
extension MarkdownTextView: DecorationGeometry {
    var textOrigin: CGPoint { CGPoint(x: textContainerInset.left, y: textContainerInset.top) }
    var viewWidth: CGFloat { bounds.width }
}

extension MarkdownTextView: StylerHost {
    var selectedCharacterRanges: [NSRange] { [selectedRange] }
}

extension MarkdownTextView: MarkdownEditing {
    var markdownStorage: NSTextStorage? { textStorage }

    var markdownSelection: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }

    /// One undoable replacement, made the way typing is (select, then insert) so
    /// the undo manager and the delegate hear of it as they do of a keystroke.
    @discardableResult
    func replace(_ range: NSRange, with text: String) -> Bool {
        guard range.location + range.length <= markdownText.length else { return false }
        settingSelection = true
        selectedRange = range
        settingSelection = false
        replacing = true
        defer { replacing = false }
        if text.isEmpty {
            if range.length > 0 { deleteBackward() }
        } else {
            insertText(text)
        }
        return true
    }

    func proposedWordRange(at location: Int) -> NSRange? {
        guard let position = position(from: beginningOfDocument, offset: location),
              let range = tokenizer.rangeEnclosingPosition(position, with: .word, inDirection: .storage(.forward)) else { return nil }
        return NSRange(location: offset(from: beginningOfDocument, to: range.start), length: offset(from: range.start, to: range.end))
    }

    func beginUndoGroup() { undoManager?.beginUndoGrouping() }

    func endUndoGroup() { undoManager?.endUndoGrouping() }

    func clipboardString() -> String? { Platform.pasteboardString() }
}

extension MarkdownTextView: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
            guard let data else { return }
            Task { @MainActor in
                guard let self, let md = AttachmentImporter.importImageData(data, document: self.document) else { return }
                self.insertMarkdown(md, ownLine: true)
            }
        }
    }
}

extension MarkdownTextView: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        // The picker's copies are the app's own (`asCopy`), in its temporary folder.
        if blockUnderCaret != nil {
            let caret = selectedRange
            replace(caret, with: "\n")
            markdownSelection = NSRange(location: caret.location + 1, length: 0)
        }
        for md in AttachmentImporter.importFiles(urls, document: document) { insertMarkdown(md, ownLine: true) }
    }
}

extension MarkdownTextView: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
