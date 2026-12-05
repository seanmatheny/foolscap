#if canImport(UIKit) && !canImport(AppKit)
import UIKit
import FoolscapCore
import FoolscapUI

/// A table as the phone's page shows it: the grid `TableLayout` laid out, drawn over the
/// table's hidden source lines. It takes no touches. The text view keeps the caret and the
/// selection and is asked where they are (`caretRect(for:)`, `selectionRects(for:)`,
/// `closestPosition(to:)`), which it answers from the grid, so the system's own caret, handles
/// and loupe stand in the cells; rows and columns are changed from the bar above the keyboard.
final class TableGridView: UIView {
    unowned let textView: MarkdownTextView

    var layout: TableLayout {
        didSet {
            if layout.size != oldValue.size { place(tableOrigin: tableOrigin) }
            setNeedsDisplay()
        }
    }

    /// Where the table's top left corner is on the page (the text view's coordinates).
    private(set) var tableOrigin: CGPoint = .zero
    /// Should the system's caret not follow `caretRect(for:)` on some release, the grid can draw
    /// one itself.
    var drawsOwnCaret = false

    /// A point of paper round the table, so the outer rules are not cut.
    private static let margin: CGFloat = 1

    init(textView: MarkdownTextView, layout: TableLayout) {
        self.textView = textView
        self.layout = layout
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func place(tableOrigin origin: CGPoint) {
        tableOrigin = origin
        let size = layout.size, m = Self.margin
        let wanted = CGRect(x: origin.x - m, y: origin.y - m, width: size.width + 2 * m, height: size.height + 2 * m)
        guard frame != wanted else { return }
        frame = wanted
        setNeedsDisplay()
    }

    func selectionChanged() { setNeedsDisplay() }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        // A selection inside a cell is the system's to draw (`selectionRects(for:)`); only a
        // table selected whole is washed here, where the system would show slivers.
        let selection = textView.selectedRange
        let whole = selection.length > 0 && selection.location <= layout.source.start && selection.upperBound >= layout.source.end
        let caret = drawsOwnCaret && textView.isFirstResponder && selection.length == 0 ? selection.location : nil
        layout.draw(in: ctx, at: CGPoint(x: Self.margin, y: Self.margin), palette: textView.palette,
                    selection: whole ? selection : nil, caret: caret)
    }
}

/// A selection rectangle in a cell, as the system's selection view wants it.
final class GridSelectionRect: UITextSelectionRect {
    private let frame: CGRect
    private let first: Bool
    private let last: Bool

    init(rect: CGRect, first: Bool, last: Bool) {
        frame = rect
        self.first = first
        self.last = last
    }

    override var rect: CGRect { frame }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var containsStart: Bool { first }
    override var containsEnd: Bool { last }
    override var isVertical: Bool { false }
}
#endif
