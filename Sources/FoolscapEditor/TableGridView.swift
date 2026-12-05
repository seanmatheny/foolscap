#if canImport(AppKit)
import AppKit
import FoolscapCore
import FoolscapUI

/// A table as the Mac page shows it: the grid `TableLayout` laid out, drawn over the table's
/// hidden source lines by the overlay controller. The text view keeps the caret, the selection
/// and every key; this view shows them (the caret is a small view of its own that blinks, since
/// the text view's sits in a hairline), turns clicks and drags into selections in the text, and
/// carries the mouse's ways of changing the table:
///
/// - a `+` bar under the last row and one beside the last column, each adding one at the end;
/// - a handle on the left rule beside the row under the pointer and one on the top rule over
///   the column under it, each opening that row's or column's menu;
/// - the right-click menu of a cell, with all of it.
///
/// Every change goes through the text view's own commands (`TableEditing.swift`), after the
/// caret has been put in the cell it is about, so a click here and a key do the same thing.
final class TableGridView: NSView {
    unowned let textView: MarkdownTextView

    var layout: TableLayout {
        didSet {
            if layout.size != oldValue.size { place(tableOrigin: tableOrigin) }
            needsDisplay = true
            updateCaret(restartBlink: false)
        }
    }

    /// Where the table's top left corner is on the page (the text view's coordinates).
    private(set) var tableOrigin: CGPoint = .zero

    /// Paper round the table inside this view: room for the handles and the `+` bars.
    private static let padding = NSEdgeInsets(top: 8, left: 8, bottom: 16, right: 16)
    private var inset: CGPoint { CGPoint(x: Self.padding.left, y: Self.padding.top) }

    private let caretView = NSView()
    private var blink: Timer?
    private var tracking: NSTrackingArea?
    /// The pointer, in the table's coordinates, while it is over this view.
    private var pointer: CGPoint?
    /// What the hover drawing last showed: redrawn only when it changes.
    private var shown: Hover?
    /// A press in a cell: the drag that follows selects within that cell from `anchor`.
    private var press: (row: Int, column: Int, anchor: Int)?

    init(textView: MarkdownTextView, layout: TableLayout) {
        self.textView = textView
        self.layout = layout
        super.init(frame: .zero)
        caretView.wantsLayer = true
        caretView.isHidden = true
        addSubview(caretView)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func place(tableOrigin origin: CGPoint) {
        tableOrigin = origin
        let size = layout.size, p = Self.padding
        let wanted = CGRect(x: origin.x - p.left, y: origin.y - p.top,
                            width: size.width + p.left + p.right, height: size.height + p.top + p.bottom)
        guard frame != wanted else { return }
        frame = wanted
        needsDisplay = true
        updateCaret(restartBlink: false)
    }

    // MARK: Caret and selection

    /// The selection moved, or the keys came or went.
    func selectionChanged() {
        needsDisplay = true
        updateCaret(restartBlink: true)
    }

    private var showsCaret: Bool {
        guard let window, window.isKeyWindow, window.firstResponder === textView, textView.isEditable else { return false }
        let selection = textView.selectedRange()
        return selection.length == 0 && layout.source.position(of: selection.location) != nil
    }

    private func updateCaret(restartBlink: Bool) {
        guard showsCaret, let bar = layout.caretBar(for: textView.selectedRange().location, palette: textView.palette) else {
            caretView.isHidden = true
            blink?.invalidate()
            blink = nil
            return
        }
        caretView.layer?.backgroundColor = textView.palette.ink.cgColor
        caretView.frame = bar.offsetBy(dx: inset.x, dy: inset.y)
        guard restartBlink || blink == nil else { return }
        caretView.isHidden = false
        blink?.invalidate()
        let timer = Timer(timeInterval: 0.55, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.caretView.isHidden.toggle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        blink = timer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateCaret(restartBlink: false)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // A printed page (the PDF export) shows the table alone: no selection, no handles.
        let onScreen = NSGraphicsContext.currentContextDrawingToScreen()
        layout.draw(in: ctx, at: inset, palette: textView.palette, selection: onScreen ? textView.selectedRange() : nil, caret: nil)
        guard onScreen, textView.isEditable, let pointer else { return }
        drawChrome(in: ctx, pointer: pointer)
    }

    // MARK: Hover chrome

    private enum Spot: Equatable {
        case cell(row: Int, column: Int)
        case rowHandle(Int)
        case columnHandle(Int)
        case addRow
        case addColumn
    }

    private struct Hover: Equatable {
        var row: Int
        var column: Int
        var spot: Spot?
    }

    /// The handle on the left rule, beside row `row`.
    private func rowHandle(_ row: Int) -> CGRect {
        let cell = layout.cellRect(row: row, column: 0)
        let height = min(22, cell.height - 6)
        return CGRect(x: -5, y: (cell.midY - height / 2).rounded(), width: 10, height: height)
    }

    /// The handle on the top rule, over column `column`.
    private func columnHandle(_ column: Int) -> CGRect {
        let cell = layout.cellRect(row: 0, column: column)
        let width = min(26, cell.width - 6)
        return CGRect(x: (cell.midX - width / 2).rounded(), y: -5, width: width, height: 10)
    }

    private var addRowBar: CGRect { CGRect(x: 0, y: layout.size.height + 3, width: layout.size.width, height: 10) }
    private var addColumnBar: CGRect { CGRect(x: layout.size.width + 3, y: 0, width: 10, height: layout.size.height) }

    /// What a click at `p` (the table's coordinates) is on; nil for the paper round the table.
    private func spot(at p: CGPoint) -> Spot? {
        guard layout.rowCount > 0, layout.columnCount > 0 else { return nil }
        let row = layout.row(atY: p.y), column = layout.column(atX: p.x)
        if textView.isEditable {
            if rowHandle(row).insetBy(dx: -2, dy: -2).contains(p) { return .rowHandle(row) }
            if columnHandle(column).insetBy(dx: -2, dy: -2).contains(p) { return .columnHandle(column) }
            if addRowBar.insetBy(dx: 0, dy: -2).contains(p) { return .addRow }
            if addColumnBar.insetBy(dx: -2, dy: 0).contains(p) { return .addColumn }
        }
        if layout.cell(at: p) != nil { return .cell(row: row, column: column) }
        return nil
    }

    private func hover(at p: CGPoint) -> Hover {
        Hover(row: layout.row(atY: p.y), column: layout.column(atX: p.x), spot: spot(at: p))
    }

    private func drawChrome(in ctx: CGContext, pointer p: CGPoint) {
        guard layout.rowCount > 0, layout.columnCount > 0 else { return }
        let palette = textView.palette
        let hover = hover(at: p)
        ctx.saveGState()
        ctx.translateBy(x: inset.x, y: inset.y)

        func bar(_ rect: CGRect, hot: Bool) {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.setFillColor((hot ? palette.accent.withAlphaComponent(0.26) : palette.ink.withAlphaComponent(0.07)).cgColor)
            ctx.fillPath()
            ctx.setStrokeColor((hot ? palette.accent : palette.ink.withAlphaComponent(0.45)).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            let c = CGPoint(x: rect.midX, y: rect.midY)
            ctx.move(to: CGPoint(x: c.x - 3, y: c.y))
            ctx.addLine(to: CGPoint(x: c.x + 3, y: c.y))
            ctx.move(to: CGPoint(x: c.x, y: c.y - 3))
            ctx.addLine(to: CGPoint(x: c.x, y: c.y + 3))
            ctx.strokePath()
        }
        bar(addRowBar, hot: hover.spot == .addRow)
        bar(addColumnBar, hot: hover.spot == .addColumn)

        func handle(_ rect: CGRect, hot: Bool) {
            guard rect.width >= 8, rect.height >= 8 else { return }
            let path = CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor((hot ? palette.accent : palette.paper).cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor((hot ? palette.accent : palette.ink.withAlphaComponent(0.4)).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
            ctx.setFillColor((hot ? palette.paper : palette.ink.withAlphaComponent(0.6)).cgColor)
            let tall = rect.height > rect.width
            for i in -1...1 {
                let c = CGPoint(x: rect.midX + (tall ? 0 : CGFloat(i) * 4), y: rect.midY + (tall ? CGFloat(i) * 4 : 0))
                ctx.fillEllipse(in: CGRect(x: c.x - 1, y: c.y - 1, width: 2, height: 2))
            }
        }
        handle(rowHandle(hover.row), hot: hover.spot == .rowHandle(hover.row))
        handle(columnHandle(hover.column), hot: hover.spot == .columnHandle(hover.column))
        ctx.restoreGState()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func tablePoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x - inset.x, y: p.y - inset.y)
    }

    private func pointerMoved(_ event: NSEvent?) {
        pointer = event.map(tablePoint)
        let now = pointer.map(hover(at:))
        guard now != shown else { return }
        shown = now
        needsDisplay = true
        switch now?.spot {
        case .rowHandle, .columnHandle, .addRow, .addColumn: NSCursor.arrow.set()
        default: break
        }
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }
    override func mouseExited(with event: NSEvent) { pointerMoved(nil) }

    override func resetCursorRects() {
        addCursorRect(CGRect(origin: inset, size: layout.size), cursor: .iBeam)
    }

    /// Only the table and its controls take the mouse; the paper round it is the note's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview else { return nil }
        let local = convert(point, from: superview)
        return spot(at: CGPoint(x: local.x - inset.x, y: local.y - inset.y)) != nil ? self : nil
    }

    // MARK: Clicks

    /// The cell the caret is in, when it is one of this table's.
    private var caretCell: (row: Int, column: Int)? {
        guard let cell = textView.tableCellUnderCaret, cell.table.span == layout.source.span else { return nil }
        return (cell.row, cell.column)
    }

    /// Put the caret in a cell of this table, unless it is there already.
    private func moveCaret(row: Int, column: Int) {
        if let at = caretCell, at.row == row, at.column == column { return }
        textView.placeCaret(inTableAt: layout.source.span.first, row: row, column: column)
    }

    override func mouseDown(with event: NSEvent) {
        let p = tablePoint(event)
        guard let spot = spot(at: p) else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(textView)
        press = nil
        switch spot {
        case .addRow:
            moveCaret(row: layout.rowCount - 1, column: caretCell?.column ?? 0)
            textView.addTableRowBelow(nil)
        case .addColumn:
            moveCaret(row: caretCell?.row ?? 0, column: layout.columnCount - 1)
            textView.addTableColumnRight(nil)
        case .rowHandle(let row):
            let at = rowHandle(row)
            moveCaret(row: row, column: caretCell?.column ?? 0)
            rowMenu(row: row).popUp(positioning: nil, at: CGPoint(x: at.minX + inset.x, y: at.maxY + inset.y + 4), in: self)
        case .columnHandle(let column):
            let at = columnHandle(column)
            moveCaret(row: caretCell?.row ?? 0, column: column)
            columnMenu(column: column).popUp(positioning: nil, at: CGPoint(x: at.minX + inset.x, y: at.maxY + inset.y + 4), in: self)
        case .cell(let row, let column):
            guard let offset = layout.offset(at: p, row: row, column: column),
                  let range = layout.source.editRange(row: row, column: column) else {
                // A row the file has short of this column: it is filled out, and the caret goes in.
                textView.placeCaret(inTableAt: layout.source.span.first, row: row, column: column)
                return
            }
            let selection = textView.selectedRange()
            if event.modifierFlags.contains(.shift), selection.location >= range.location, selection.upperBound <= range.upperBound {
                // ⇧-click extends from the end of the selection further from the click.
                let anchor = abs(offset - selection.location) > abs(offset - selection.upperBound) ? selection.location : selection.upperBound
                textView.setSelectedRange(NSRange(location: min(anchor, offset), length: abs(offset - anchor)))
                press = (row, column, anchor)
            } else if event.clickCount == 2 {
                let word = textView.proposedWordRange(at: offset) ?? NSRange(location: offset, length: 0)
                let lo = max(word.location, range.location), hi = min(word.upperBound, range.upperBound)
                textView.setSelectedRange(hi > lo ? NSRange(location: lo, length: hi - lo) : NSRange(location: offset, length: 0))
            } else if event.clickCount >= 3 {
                textView.setSelectedRange(range)
            } else {
                textView.setSelectedRange(NSRange(location: offset, length: 0))
                press = (row, column, offset)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let offset = layout.offset(at: tablePoint(event), row: press.row, column: press.column) else { return }
        textView.setSelectedRange(NSRange(location: min(press.anchor, offset), length: abs(offset - press.anchor)))
    }

    override func mouseUp(with event: NSEvent) { press = nil }

    // MARK: Menus

    private func item(_ command: EditorCommand, enabled: Bool = true, checked: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: command.title, action: command.selector, keyEquivalent: "")
        item.target = textView
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        return item
    }

    private func alignmentItems(column: Int) -> [NSMenuItem] {
        let now = layout.source.alignment(column: column)
        return [item(.tableAlignLeft, checked: now == .left), item(.tableAlignCenter, checked: now == .center),
                item(.tableAlignRight, checked: now == .right)]
    }

    private func menu(_ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items { menu.addItem(item) }
        return menu
    }

    private func rowMenu(row: Int) -> NSMenu {
        menu([item(.tableRowAbove, enabled: row > 0), item(.tableRowBelow), .separator(), item(.tableDeleteRow, enabled: row > 0)])
    }

    private func columnMenu(column: Int) -> NSMenu {
        menu([item(.tableColumnLeft), item(.tableColumnRight), .separator()] + alignmentItems(column: column)
             + [.separator(), item(.tableDeleteColumn)])
    }

    /// The right-click menu: the row's or column's on a handle, everything in a cell.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard textView.isEditable else { return nil }
        let p = tablePoint(event)
        window?.makeFirstResponder(textView)
        switch spot(at: p) {
        case .rowHandle(let row):
            moveCaret(row: row, column: caretCell?.column ?? 0)
            return rowMenu(row: row)
        case .columnHandle(let column):
            moveCaret(row: caretCell?.row ?? 0, column: column)
            return columnMenu(column: column)
        case .cell(let row, let column):
            // A right click outside the selection moves the caret to the click.
            let selection = textView.selectedRange()
            if let offset = layout.offset(at: p, row: row, column: column) {
                let inSelection = caretCell.map { $0.row == row && $0.column == column } == true
                    && offset >= selection.location && offset <= selection.upperBound
                if !inSelection { textView.setSelectedRange(NSRange(location: offset, length: 0)) }
            } else {
                textView.placeCaret(inTableAt: layout.source.span.first, row: row, column: column)
            }
            func edit(_ title: String, _ action: Selector, enabled: Bool) -> NSMenuItem {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = textView
                item.isEnabled = enabled
                return item
            }
            let some = textView.selectedRange().length > 0
            return menu([edit("Cut", #selector(NSText.cut(_:)), enabled: some), edit("Copy", #selector(NSText.copy(_:)), enabled: some),
                         edit("Paste", #selector(NSText.paste(_:)), enabled: true), .separator(),
                         item(.tableRowAbove, enabled: row > 0), item(.tableRowBelow), item(.tableColumnLeft), item(.tableColumnRight),
                         .separator()] + alignmentItems(column: column)
                        + [.separator(), item(.tableDeleteRow, enabled: row > 0), item(.tableDeleteColumn), item(.tableDelete)])
        default:
            return nil
        }
    }
}
#endif
