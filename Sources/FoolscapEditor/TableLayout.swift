import Foundation
import CoreGraphics
import FoolscapCore
import FoolscapUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// One table laid out as a grid: column widths that suit the text, cells that wrap, rows a whole
/// number of ruled lines tall. Both platforms' `TableGridView` draw it and ask it where things
/// are; all coordinates here are the table's own, y down, the origin at its top left corner.
///
/// Each cell is a small TextKit 2 stack of its own over the cell's characters (the same
/// characters as in the note, one for one: `MarkdownStyler.cellString`), so an offset in a cell
/// is an offset in the note and the caret, drawn by the grid, sits where the text view's
/// selection says. The note's own layout manager is never touched from here, which is what
/// lets a table be laid out again inside the storage's edit processing.
@MainActor
final class TableLayout {
    /// Paper either side of a cell's text.
    static let padX: CGFloat = 10
    /// The narrowest a column's text may be squeezed.
    static let squeezedColumn: CGFloat = 20
    /// The longest word a column is kept wide enough for; longer ones (an address) break.
    static let longestWord: CGFloat = 130

    let source: TableSource
    /// The width the table may take: the text column's.
    let width: CGFloat
    let pitch: CGFloat
    /// What the cells were styled with: a layout made for another theme or type size is not reused.
    let stamp: String
    /// Rule positions: `columnX[c]` is the left edge of column `c`, the last entry the table's
    /// right edge; `rowY` likewise down the rows.
    private(set) var columnX: [CGFloat] = [0]
    private(set) var rowY: [CGFloat] = [0]
    /// From a row's top rule to the top of its first line of text, so that capitals stand midway
    /// between a single-line row's two rules.
    let textInset: CGFloat
    private(set) var boxes: [[CellBox]] = []

    var size: CGSize { CGSize(width: columnX.last ?? 0, height: rowY.last ?? 0) }
    var rowCount: Int { boxes.count }
    var columnCount: Int { max(0, columnX.count - 1) }
    func rowHeight(_ row: Int) -> CGFloat { rowY[row + 1] - rowY[row] }

    /// Lay the table out. `selection` is the note's (a cell under it shows the syntax the caret
    /// touches); cells whose text and look are as they were in `previous` keep their layout.
    init(source: TableSource, width: CGFloat, styler: MarkdownStyler, selection: NSRange?, reusing previous: TableLayout?) {
        self.source = source
        self.width = width
        let palette = styler.palette
        pitch = palette.pitch
        stamp = "\(palette.body.fontName)/\(palette.body.pointSize)/\(palette.pitch)/\(palette.ink)/\(palette.accent)/\(palette.isDark)"
        textInset = ((palette.pitch + palette.body.capHeight) / 2 - Self.baseline(palette)).rounded()

        var pool: [CellBox.Key: [CellBox]] = [:]
        if let previous, previous.stamp == stamp {
            for box in previous.boxes.joined() { pool[box.key, default: []].append(box) }
        }
        let columns = max(1, source.columnCount)
        for row in 0..<source.rows.count {
            var line: [CellBox] = []
            for column in 0..<columns {
                let text = source.shownText(row: row, column: column)
                var local: NSRange?
                if let selection, let range = source.editRange(row: row, column: column),
                   selection.location <= range.upperBound, selection.upperBound >= range.location {
                    let lo = max(selection.location, range.location), hi = min(selection.upperBound, range.upperBound)
                    local = NSRange(location: lo - range.location, length: hi - lo)
                }
                let alignment = source.alignment(column: column)
                let shown = MarkdownStyler.shownSyntax(in: text, selection: local)
                let key = CellBox.Key(text: text, header: row == 0, alignment: alignment, shown: shown.map { "\($0.location),\($0.length)" }.joined(separator: ";"))
                if let box = pool[key]?.popLast() {
                    line.append(box)
                } else {
                    let align: NSTextAlignment = alignment == .center ? .center : alignment == .right ? .right : .left
                    line.append(CellBox(key: key, string: styler.cellString(text, header: row == 0, alignment: align, selection: local), pitch: pitch))
                }
            }
            boxes.append(line)
        }

        // Columns as wide as their longest cell when the table fits; else each gives up room in
        // proportion to what it has over its longest word, and the cells wrap.
        let floorWidth = (palette.body.pointSize * 3.2).rounded()
        var natural = [CGFloat](repeating: floorWidth, count: columns)
        var least = [CGFloat](repeating: Self.squeezedColumn, count: columns)
        for line in boxes {
            for (column, box) in line.enumerated() {
                natural[column] = max(natural[column], box.natural)
                least[column] = max(least[column], min(box.longestWord, Self.longestWord))
            }
        }
        for column in 0..<columns { least[column] = min(least[column], natural[column]) }
        let room = max(CGFloat(columns) * Self.squeezedColumn, width - CGFloat(columns) * 2 * Self.padX - 1)
        var widths = natural
        let wanted = natural.reduce(0, +)
        if wanted > room {
            let needed = least.reduce(0, +)
            if needed < room {
                let share = (room - needed) / (wanted - needed)
                widths = (0..<columns).map { (least[$0] + (natural[$0] - least[$0]) * share).rounded(.down) }
            } else {
                widths = least.map { max(Self.squeezedColumn, ($0 * room / needed).rounded(.down)) }
            }
        }
        for column in 0..<columns { columnX.append(columnX[column] + widths[column] + 2 * Self.padX) }
        for line in boxes {
            var height = pitch
            for (column, box) in line.enumerated() {
                box.layOut(width: widths[column])
                height = max(height, box.height)
            }
            rowY.append((rowY.last ?? 0) + height)
        }
    }

    /// Where the baseline of a line of body text falls within its band, measured once per face.
    private static var baselines: [String: CGFloat] = [:]

    private static func baseline(_ palette: EditorPalette) -> CGFloat {
        let key = "\(palette.body.fontName)/\(palette.body.pointSize)/\(palette.pitch)"
        if let cached = baselines[key] { return cached }
        let box = CellBox(key: CellBox.Key(text: "Ag", header: false, alignment: .none, shown: ""),
                          string: NSAttributedString(string: "Ag", attributes: palette.baseAttributes), pitch: palette.pitch)
        box.layOut(width: 1000)
        let baseline = box.firstBaseline ?? palette.pitch * 0.74
        baselines[key] = baseline
        return baseline
    }

    // MARK: Where things are

    /// The whole cell, rule to rule.
    func cellRect(row: Int, column: Int) -> CGRect {
        CGRect(x: columnX[column], y: rowY[row], width: columnX[column + 1] - columnX[column], height: rowY[row + 1] - rowY[row])
    }

    /// Where a cell's text starts.
    private func textOrigin(row: Int, column: Int) -> CGPoint {
        CGPoint(x: columnX[column] + Self.padX, y: rowY[row] + textInset)
    }

    func column(atX x: CGFloat) -> Int {
        guard columnCount > 0 else { return 0 }
        return min(columnCount - 1, max(0, (columnX.firstIndex { $0 > x } ?? columnCount) - 1))
    }

    func row(atY y: CGFloat) -> Int {
        guard rowCount > 0 else { return 0 }
        return min(rowCount - 1, max(0, (rowY.firstIndex { $0 > y } ?? rowCount) - 1))
    }

    /// The cell under a point; nil off the table.
    func cell(at point: CGPoint) -> (row: Int, column: Int)? {
        guard rowCount > 0, CGRect(origin: .zero, size: size).contains(point) else { return nil }
        return (row(atY: point.y), column(atX: point.x))
    }

    /// The place in the note for a caret at `point`, in the cell there. Nil when the row has no
    /// such cell in the file yet (a row short of its columns).
    func offset(at point: CGPoint, row: Int? = nil, column: Int? = nil) -> Int? {
        guard rowCount > 0 else { return nil }
        let r = row ?? self.row(atY: point.y), c = column ?? self.column(atX: point.x)
        guard let range = source.editRange(row: r, column: c) else { return nil }
        let origin = textOrigin(row: r, column: c)
        return range.location + min(range.length, boxes[r][c].index(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y)))
    }

    /// The caret's rectangle (a line of text tall) for a place in the note; nil off the table's cells.
    func caretRect(for offset: Int) -> CGRect? {
        guard let (r, c) = source.position(of: offset), let range = source.editRange(row: r, column: c) else { return nil }
        let origin = textOrigin(row: r, column: c)
        return boxes[r][c].caretRect(at: offset - range.location).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// The rectangles a selection inside one cell covers.
    func selectionRects(for selection: NSRange) -> [CGRect] {
        guard selection.length > 0, let (r, c) = source.position(of: selection.location), let range = source.editRange(row: r, column: c) else { return [] }
        let local = NSRange(location: selection.location - range.location, length: min(selection.upperBound, range.upperBound) - selection.location)
        let origin = textOrigin(row: r, column: c)
        return boxes[r][c].selectionRects(for: local).map { $0.offsetBy(dx: origin.x, dy: origin.y) }
    }

    /// Up or down a line from a caret: within a wrapped cell, else into the cell over or under
    /// it. Nil when that leaves the table.
    func offset(from offset: Int, movingBy delta: Int) -> Int? {
        guard let (r, c) = source.position(of: offset), let range = source.editRange(row: r, column: c) else { return nil }
        let box = boxes[r][c]
        let caret = box.caretRect(at: offset - range.location)
        let y = caret.midY + CGFloat(delta) * pitch
        if y >= 0, y < box.height { return range.location + min(range.length, box.index(at: CGPoint(x: caret.minX, y: y))) }
        let next = r + delta
        guard next >= 0, next < rowCount else { return nil }
        let x = columnX[c] + Self.padX + caret.minX
        return entry(row: next, x: x, fromTop: delta > 0)
    }

    /// The place a caret coming onto row `row` at `x` lands: its first line from above, its last from below.
    func entry(row: Int, x: CGFloat, fromTop: Bool) -> Int? {
        guard row >= 0, row < rowCount else { return nil }
        var c = column(atX: x)
        // A row short of that column: its last cell.
        while c > 0, source.editRange(row: row, column: c) == nil { c -= 1 }
        guard let range = source.editRange(row: row, column: c) else { return nil }
        let box = boxes[row][c]
        let origin = textOrigin(row: row, column: c)
        let y = fromTop ? pitch / 2 : box.height - pitch / 2
        return range.location + min(range.length, box.index(at: CGPoint(x: x - origin.x, y: y)))
    }

    // MARK: Drawing

    /// Paint the table with its top left corner at `origin` in a y-down context that is the
    /// platform's current one. `selection` is the note's selection when the note has the keys
    /// (its highlight inside a cell, or the wash over a table selected whole); `caret` the place
    /// to draw the caret, when it is this table's to draw and lit.
    func draw(in ctx: CGContext, at origin: CGPoint, palette: EditorPalette, selection: NSRange?, caret: Int?) {
        guard rowCount > 0 else { return }
        let size = self.size
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        // The header's band.
        ctx.setFillColor(palette.codeBackground.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: rowY[1]))
        if let selection, selection.length > 0 {
            ctx.setFillColor(palette.selection.cgColor)
            if selection.location <= source.start, selection.upperBound >= source.end {
                ctx.fill(CGRect(origin: .zero, size: size))
            } else {
                for rect in selectionRects(for: selection) { ctx.fill(rect) }
            }
        }
        for (r, line) in boxes.enumerated() {
            for (c, box) in line.enumerated() { box.draw(at: textOrigin(row: r, column: c), in: ctx) }
        }
        // Rules: between columns and rows, firmer round the outside and under the header.
        let light = palette.ink.withAlphaComponent(palette.isDark ? 0.2 : 0.14).cgColor
        let firm = palette.ink.withAlphaComponent(palette.isDark ? 0.42 : 0.32).cgColor
        func rule(_ rect: CGRect, _ color: CGColor) { ctx.setFillColor(color); ctx.fill(rect) }
        for (i, x) in columnX.enumerated() {
            let outer = i == 0 || i == columnX.count - 1
            rule(CGRect(x: (x - 0.5).rounded(), y: 0, width: 1, height: size.height), outer ? firm : light)
        }
        for (i, y) in rowY.enumerated() {
            let strong = i <= 1 || i == rowY.count - 1
            rule(CGRect(x: 0, y: (y - 0.5).rounded(), width: size.width, height: 1), strong ? firm : light)
        }
        if let caret, let bar = caretBar(for: caret, palette: palette) {
            ctx.setFillColor(palette.ink.cgColor)
            ctx.fill(bar)
        }
        ctx.restoreGState()
    }

    /// The bar a caret at `offset` is drawn as: as tall as the body face, on its line.
    func caretBar(for offset: Int, palette: EditorPalette) -> CGRect? {
        guard let rect = caretRect(for: offset) else { return nil }
        let ascent = palette.body.ascender, descent = -palette.body.descender
        let baseline = rect.minY + Self.baseline(palette)
        return CGRect(x: (rect.minX - 0.5).rounded(), y: baseline - ascent - 1, width: Self.caretWidth, height: ascent + descent + 2)
    }

    #if canImport(AppKit)
    static let caretWidth: CGFloat = 1.5
    #else
    static let caretWidth: CGFloat = 2
    #endif
}

/// One cell's text, laid out to a width.
@MainActor
final class CellBox {
    struct Key: Hashable {
        var text: String
        var header: Bool
        var alignment: MarkdownTable.Alignment
        /// The syntax runs showing under the selection, as text.
        var shown: String
    }

    let key: Key
    let string: NSAttributedString
    let pitch: CGFloat
    /// The text's width on one line, and its longest word's: what the column would like and the
    /// least it can do without breaking a word.
    let natural: CGFloat
    let longestWord: CGFloat
    private(set) var width: CGFloat = -1
    private(set) var height: CGFloat
    private var content: NSTextContentStorage?
    private var layout: NSTextLayoutManager?

    init(key: Key, string: NSAttributedString, pitch: CGFloat) {
        self.key = key
        self.string = string
        self.pitch = pitch
        height = pitch
        // A point over, so the laid-out line never wraps on a rounding.
        natural = string.length == 0 ? 0 : ceil(string.size().width) + 1
        var longest: CGFloat = 0
        let ns = string.string as NSString
        var start = 0
        for i in 0...ns.length {
            let space = i == ns.length || ns.character(at: i) == 0x20 || ns.character(at: i) == 0x09
            guard space else { continue }
            if i > start { longest = max(longest, ceil(string.attributedSubstring(from: NSRange(location: start, length: i - start)).size().width) + 1) }
            start = i + 1
        }
        longestWord = longest
    }

    func layOut(width: CGFloat) {
        guard width != self.width else { return }
        self.width = width
        guard string.length > 0 else { height = pitch; return }
        let layout: NSTextLayoutManager
        if let existing = self.layout, let container = existing.textContainer {
            // A reused cell in a column that changed width (typing in a squeezed table
            // changes most columns' widths): the same stack, laid out again, rather than
            // a new storage, content storage, layout manager and container per cell.
            container.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            existing.invalidateLayout(for: existing.documentRange)
            layout = existing
        } else {
            let content = NSTextContentStorage()
            content.textStorage = NSTextStorage(attributedString: string)
            layout = NSTextLayoutManager()
            content.addTextLayoutManager(layout)
            let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layout.textContainer = container
            self.content = content
            self.layout = layout
        }
        var lines = 0
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            lines += fragment.textLineFragments.filter { $0.characterRange.length > 0 }.count
            return true
        }
        height = CGFloat(max(1, lines)) * pitch
    }

    /// Where the first line's baseline falls under the box's top.
    var firstBaseline: CGFloat? {
        var baseline: CGFloat?
        layout?.enumerateTextLayoutFragments(from: layout?.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let line = fragment.textLineFragments.first, line.glyphOrigin.y > 0 {
                baseline = fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + line.glyphOrigin.y
            }
            return false
        }
        return baseline
    }

    func draw(at origin: CGPoint, in ctx: CGContext) {
        guard let layout else { return }
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            fragment.draw(at: CGPoint(x: origin.x + frame.minX, y: origin.y + frame.minY), in: ctx)
            return true
        }
    }

    /// Every line of the cell: its frame in the box and its characters.
    private var lines: [(frame: CGRect, line: NSTextLineFragment)] {
        var out: [(CGRect, NSTextLineFragment)] = []
        guard let layout else { return [] }
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            for line in fragment.textLineFragments where line.characterRange.length > 0 {
                out.append((line.typographicBounds.offsetBy(dx: frame.minX, dy: frame.minY), line))
            }
            return true
        }
        return out
    }

    /// The caret index (0…length) nearest a point in the box.
    func index(at point: CGPoint) -> Int {
        let lines = self.lines
        guard !lines.isEmpty else { return 0 }
        let hit = lines.first { point.y < $0.frame.maxY } ?? lines[lines.count - 1]
        let range = hit.line.characterRange
        let isLast = range.upperBound >= string.length
        // A wrapped line ends with the space it broke at: a caret after that space would show
        // at the start of the next line, so the line's end is before it.
        let end = isLast ? range.upperBound : max(range.location, range.upperBound - 1)
        if point.x <= hit.frame.minX { return range.location }
        if point.x >= hit.frame.maxX { return end }
        let local = CGPoint(x: point.x - hit.frame.minX, y: hit.frame.height / 2)
        var index = hit.line.characterIndex(for: local)
        guard index != NSNotFound else { return end }
        if hit.line.fractionOfDistanceThroughGlyph(for: local) > 0.5 { index += 1 }
        return min(max(index, range.location), end)
    }

    /// The caret's place at an index: the left edge of a rectangle one line tall.
    func caretRect(at index: Int) -> CGRect {
        let lines = self.lines
        guard let layout, !lines.isEmpty else {
            let x: CGFloat = key.alignment == .center ? max(0, width) / 2 : key.alignment == .right ? max(0, width) : 0
            return CGRect(x: x, y: 0, width: 1, height: pitch)
        }
        let index = min(max(0, index), string.length)
        if let location = layout.location(layout.documentRange.location, offsetBy: index) {
            var rect: CGRect?
            layout.enumerateTextSegments(in: NSTextRange(location: location), type: .selection, options: [.rangeNotRequired]) { _, frame, _, _ in
                rect = frame
                return false
            }
            if let rect { return CGRect(x: rect.minX, y: rect.minY, width: 1, height: pitch) }
        }
        let hit = lines.last { $0.line.characterRange.location <= index } ?? lines[lines.count - 1]
        return CGRect(x: hit.frame.maxX, y: hit.frame.minY, width: 1, height: pitch)
    }

    func selectionRects(for range: NSRange) -> [CGRect] {
        guard let layout, range.length > 0, range.upperBound <= string.length,
              let start = layout.location(layout.documentRange.location, offsetBy: range.location),
              let end = layout.location(start, offsetBy: range.length), let textRange = NSTextRange(location: start, end: end) else { return [] }
        var out: [CGRect] = []
        layout.enumerateTextSegments(in: textRange, type: .selection, options: []) { _, frame, _, _ in
            out.append(frame)
            return true
        }
        return out
    }
}
