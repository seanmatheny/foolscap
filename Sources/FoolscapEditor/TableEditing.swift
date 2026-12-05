import Foundation
import FoolscapCore
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// Tables. The file holds a plain pipe table; the page shows a grid drawn over its lines
// (`TableLayout`, `TableGridView`), which the styler has styled away. The caret is still the
// text view's own and sits in the hidden source, so typing, undo, paste and the Format commands
// are the ones the rest of the note has. What is here keeps that honest:
//
// - the caret rests only inside a cell (`tableRestingCaret`), a selection only inside one cell
//   or over a whole table (`restingSelection`);
// - one net over every edit (`tableAllowsEdit`): inside a table, text changes only within a
//   cell or by whole lines, so no key, drop or join can eat a pipe;
// - Return, Tab and the row and column commands, each a single replacement (one undo step).

/// A table as the note holds it now: where each cell is in the text.
struct TableSource {
    struct Row {
        /// The line in the block map, and where it starts in the text.
        var line: Int
        var start: Int
        var text: String
        var cells: [MarkdownTable.Cell]
    }

    var span: BlockMap.TableSpan
    /// The grid's rows, the header first (the delimiter line is no row).
    var rows: [Row]
    var alignments: [MarkdownTable.Alignment]
    /// Where the table's first line starts and its last line ends.
    var start: Int
    var end: Int

    var columnCount: Int { max(alignments.count, rows.map(\.cells.count).max() ?? 0) }

    init(_ span: BlockMap.TableSpan, in map: BlockMap) {
        self.span = span
        var rows: [Row] = []
        for index in span.lines where index != span.delimiter && index < map.lines.count {
            let line = map.lines[index]
            rows.append(Row(line: index, start: line.range.location, text: line.text, cells: MarkdownTable.cells(in: line.text)))
        }
        self.rows = rows
        alignments = span.delimiter < map.lines.count ? MarkdownTable.alignments(inDelimiter: map.lines[span.delimiter].text) ?? [] : []
        start = map.lines[span.first].range.location
        end = map.lines[min(span.last, map.lines.count - 1)].range.upperBound
    }

    func alignment(column: Int) -> MarkdownTable.Alignment { column < alignments.count ? alignments[column] : .none }

    /// Where the caret may rest in a cell, in the note's offsets; nil for a cell the row has not got.
    func editRange(row: Int, column: Int) -> NSRange? {
        guard row >= 0, row < rows.count, column >= 0, column < rows[row].cells.count else { return nil }
        let edit = rows[row].cells[column].edit
        return NSRange(location: rows[row].start + edit.location, length: edit.length)
    }

    /// The text the grid shows in a cell (the caret's range; a space just typed at its end included).
    func shownText(row: Int, column: Int) -> String {
        guard row >= 0, row < rows.count, column >= 0, column < rows[row].cells.count else { return "" }
        return (rows[row].text as NSString).substring(with: rows[row].cells[column].edit)
    }

    /// The cell holding a caret at `offset`.
    func position(of offset: Int) -> (row: Int, column: Int)? {
        for (r, row) in rows.enumerated() where offset >= row.start && offset <= row.start + (row.text as NSString).length {
            for (c, cell) in row.cells.enumerated() where offset >= row.start + cell.edit.location && offset <= row.start + cell.edit.upperBound {
                return (r, c)
            }
        }
        return nil
    }

    /// Every caret range, in the text's order.
    var editRanges: [NSRange] {
        rows.flatMap { row in row.cells.map { NSRange(location: row.start + $0.edit.location, length: $0.edit.length) } }
    }

    var model: MarkdownTable { MarkdownTable(rows: rows.map { $0.cells.map(\.text) }, alignments: alignments) }
}

extension MarkdownEditing {
    func tableSource(atLine line: Int) -> TableSource? {
        styler.gridTable(atLine: line).map { TableSource($0, in: styler.blockMap) }
    }

    /// The cell the caret is in, or the one a selection lies wholly inside.
    var tableCellUnderCaret: (table: TableSource, row: Int, column: Int)? {
        let selection = markdownSelection
        guard let line = styler.blockMap.line(at: selection.location), let source = tableSource(atLine: line.index),
              let at = source.position(of: selection.location) else { return nil }
        if selection.length > 0 {
            guard let end = source.position(of: selection.upperBound), end == at else { return nil }
        }
        return (source, at.row, at.column)
    }

    /// True when the caret or the selection's start is on a table's line.
    var selectionIsInTable: Bool {
        guard let line = styler.blockMap.line(at: markdownSelection.location) else { return false }
        return styler.gridTable(atLine: line.index) != nil
    }

    // MARK: Where the caret and a selection may rest

    /// A caret asked for on a table's line goes into a cell: where it is if that is one, a step
    /// on from the last caret into the next cell (the next row's first, then the line after the
    /// table) or back into the one before, and for a jump the nearest cell of that line.
    func tableRestingCaret(_ caret: Int, lastCaret: Int, table span: BlockMap.TableSpan) -> Int {
        let map = styler.blockMap
        let source = TableSource(span, in: map)
        let ranges = source.editRanges
        guard !ranges.isEmpty else { return caret }
        func holds(_ at: Int) -> Bool { ranges.contains { at >= $0.location && at <= $0.upperBound } }
        if holds(caret) { return caret }
        let forward = caret >= lastCaret
        func outForward() -> Int {
            if span.last + 1 < map.lines.count { return restingCaret(source.end + 1, lastCaret: source.end) }
            return holds(lastCaret) ? lastCaret : ranges[ranges.count - 1].upperBound
        }
        func outBackward() -> Int {
            if span.first > 0 { return restingCaret(source.start - 1, lastCaret: source.start) }
            return holds(lastCaret) ? lastCaret : ranges[0].location
        }
        if abs(caret - lastCaret) == 1 || !holdsLine(caret, in: source) {
            if forward { return ranges.first { $0.location >= caret }?.location ?? outForward() }
            return ranges.last { $0.upperBound <= caret }?.upperBound ?? outBackward()
        }
        // A jump (a find, a click the grid did not take): the nearest place on that line.
        guard let row = source.rows.first(where: { caret >= $0.start && caret <= $0.start + ($0.text as NSString).length }) else { return caret }
        var best = caret, distance = Int.max
        for cell in row.cells {
            let lo = row.start + cell.edit.location, hi = row.start + cell.edit.upperBound
            let at = min(max(caret, lo), hi)
            if abs(at - caret) < distance { distance = abs(at - caret); best = at }
        }
        return best
    }

    /// True when `offset` is on a row's line that has cells (not the delimiter).
    private func holdsLine(_ offset: Int, in source: TableSource) -> Bool {
        source.rows.contains { offset >= $0.start && offset <= $0.start + ($0.text as NSString).length && !$0.cells.isEmpty }
    }

    /// A selection that touches a table: inside one cell it stands; begun in a cell it stays in
    /// that cell; reaching in from outside it takes the whole table, pipes and all, which the
    /// grid shows selected (and ⌫ then removes it). `previous` is the selection it grew from.
    func restingSelection(_ range: NSRange, previous: NSRange) -> NSRange {
        guard range.length > 0 else { return range }
        let map = styler.blockMap
        guard !map.tables.isEmpty, let first = map.line(at: range.location), let last = map.line(at: range.upperBound) else { return range }
        // An end at the very edge of a table is outside it.
        let head = tableSource(atLine: first.index).flatMap { range.location < $0.end ? $0 : nil }
        let tail = tableSource(atLine: last.index).flatMap { range.upperBound > $0.start ? $0 : nil }
        guard head != nil || tail != nil else { return range }
        if let head, let tail, head.span == tail.span {
            if range.location == head.start, range.upperBound == head.end { return range }
            let cells = head.editRanges
            func cell(holding at: Int) -> NSRange? { cells.first { at >= $0.location && at <= $0.upperBound } }
            let anchor = cell(holding: previous.location) ?? cell(holding: range.upperBound) ?? cell(holding: range.location)
                ?? cells.min { abs($0.location - range.location) < abs($1.location - range.location) }
            guard let anchor else { return range }
            let lo = min(max(range.location, anchor.location), anchor.upperBound)
            let hi = min(max(range.upperBound, anchor.location), anchor.upperBound)
            return NSRange(location: lo, length: hi - lo)
        }
        var lo = range.location, hi = range.upperBound
        if let head { lo = min(lo, head.start) }
        if let tail { hi = max(hi, tail.end) }
        return NSRange(location: lo, length: hi - lo)
    }

    // MARK: The net

    /// Whether an edit may be made as far as tables go. One that touches a table's line passes
    /// only inside a single cell (and without a line break), or when it leaves every table line
    /// it touches whole: lines replaced, added or removed entire, which is the shape of the
    /// commands here and of removing the table. Everything else would cut a pipe or join a row
    /// to its neighbour: ⌫ at a cell's start, ⌦ at its end, a word deleted across a cell's edge,
    /// the line under a table joined onto its last row. Nor may a table's line be left as the
    /// note's last, where its row would have no paragraph spacing to stand in.
    func tableAllowsEdit(_ range: NSRange, replacement: String) -> Bool {
        let map = styler.blockMap
        guard !map.tables.isEmpty, let first = map.line(at: range.location), let last = map.line(at: range.upperBound) else { return true }
        let head = styler.gridTable(atLine: first.index), tail = styler.gridTable(atLine: last.index)
        guard head != nil || tail != nil else { return true }
        let a = range.location, b = range.upperBound
        if let head, first.index == last.index, first.index != head.delimiter, !replacement.contains(where: \.isNewline) {
            for cell in MarkdownTable.cells(in: first.text)
            where a >= first.range.location + cell.edit.location && b <= first.range.location + cell.edit.upperBound {
                return true
            }
        }
        let headWhole = head == nil || a == first.range.location
            || (a == first.range.upperBound && (replacement.hasPrefix("\n") || (replacement.isEmpty && b == last.range.upperBound)))
        let tailWhole = tail == nil || b == last.range.upperBound
            || (b == last.range.location && (replacement.hasSuffix("\n") || (replacement.isEmpty && a == first.range.location)))
        guard headWhole, tailWhole else { return false }
        if head != nil, replacement.isEmpty, range.length > 0, a == first.range.upperBound, b == markdownText.length { return false }
        return true
    }

    // MARK: Writing a table back

    /// Write `new` over the table's lines, replacing only the run of lines that differ, in one
    /// edit. A table that ends the note gets a line after it. False when the view refused.
    @discardableResult
    func writeTable(_ span: BlockMap.TableSpan, lines new: [String]) -> Bool {
        let map = styler.blockMap
        let old = map.lines[span.first...span.last].map(\.text)
        guard old != new, !new.isEmpty else { return true }
        func start(_ i: Int) -> Int { map.lines[span.first + i].range.location }
        func end(_ i: Int) -> Int { map.lines[span.first + i].range.upperBound }
        let endsNote = end(old.count - 1) >= markdownText.length
        let tail = endsNote ? "\n" : ""
        var p = 0
        while p < old.count, p < new.count, old[p] == new[p] { p += 1 }
        var s = 0
        if !endsNote {
            while s < old.count - p, s < new.count - p, old[old.count - 1 - s] == new[new.count - 1 - s] { s += 1 }
        }
        let oldCount = old.count - s - p
        let added = new[p..<(new.count - s)].joined(separator: "\n")
        let range: NSRange
        let text: String
        if oldCount == 0 {
            if p < old.count {
                range = NSRange(location: start(p), length: 0)
                text = added + "\n"
            } else {
                range = NSRange(location: end(old.count - 1), length: 0)
                text = "\n" + added + tail
            }
        } else if new.count - s - p == 0 {
            if p + oldCount < old.count {
                range = NSRange(location: start(p), length: start(p + oldCount) - start(p))
                text = ""
            } else {
                guard p > 0 else { return false }
                range = NSRange(location: end(p - 1), length: end(old.count - 1) - end(p - 1))
                text = tail
            }
        } else {
            range = NSRange(location: start(p), length: end(p + oldCount - 1) - start(p))
            text = added + tail
        }
        return replace(range, with: text)
    }

    /// Put the caret in a cell of the table whose header is on line `first`: at `offset` within
    /// the cell's text, or at its end. A row short of that cell is filled out first.
    func placeCaret(inTableAt first: Int, row: Int, column: Int, offset: Int? = nil) {
        guard var source = tableSource(atLine: first), !source.rows.isEmpty else { return }
        let row = min(max(0, row), source.rows.count - 1)
        let column = min(max(0, column), max(0, source.columnCount - 1))
        if source.editRange(row: row, column: column) == nil {
            guard writeTable(source.span, lines: source.model.lines()), let filled = tableSource(atLine: first) else { return }
            source = filled
        }
        guard let range = source.editRange(row: row, column: column) else { return }
        markdownSelection = NSRange(location: range.location + min(max(0, offset ?? range.length), range.length), length: 0)
    }

    // MARK: Return, Tab and typing

    /// Return in a cell goes to the cell below; from the last row it makes a new row, and on a
    /// last row left empty it ends the table instead, the row becoming an empty line under it
    /// (the way an empty item ends a list). False outside a table.
    func tableReturn() -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return selectionIsInTable }
        guard row == source.rows.count - 1 else {
            placeCaret(inTableAt: source.span.first, row: row + 1, column: column)
            return true
        }
        if row >= 1, source.rows[row].cells.allSatisfy(\.text.isEmpty) {
            let line = styler.blockMap.lines[source.rows[row].line]
            if replace(line.range, with: "") { markdownSelection = NSRange(location: line.range.location, length: 0) }
            return true
        }
        return tableAddRow(above: false)
    }

    /// Tab goes to the next cell (the next row's first, and from the last cell a new row);
    /// ⇧Tab to the one before. False outside a table.
    func tableTab(forward: Bool) -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return selectionIsInTable }
        let first = source.span.first, columns = source.columnCount
        if forward {
            if column + 1 < columns {
                placeCaret(inTableAt: first, row: row, column: column + 1)
            } else if row + 1 < source.rows.count {
                placeCaret(inTableAt: first, row: row + 1, column: 0)
            } else {
                var model = source.model
                model.insertRow(at: source.rows.count)
                if writeTable(source.span, lines: model.lines()) { placeCaret(inTableAt: first, row: row + 1, column: 0) }
            }
        } else if column > 0 {
            placeCaret(inTableAt: first, row: row, column: column - 1)
        } else if row > 0 {
            placeCaret(inTableAt: first, row: row - 1, column: columns - 1)
        }
        return true
    }

    /// A `|` typed in a cell is written `\|`, or it would cut the cell in two.
    func tableTyped(_ text: String) -> Bool {
        guard text == "|", tableCellUnderCaret != nil else { return false }
        let selection = markdownSelection
        if replace(selection, with: "\\|") { markdownSelection = NSRange(location: selection.location + 2, length: 0) }
        return true
    }

    /// Return at the end of a line just typed as a table's header, `| Item | Owner |`, makes the
    /// table: the delimiter line and an empty first row under it, the caret in that row.
    func tableFromTypedHeader() -> Bool {
        let caret = markdownSelection
        let map = styler.blockMap
        guard caret.length == 0, let line = map.line(at: caret.location), line.kind == .plain, caret.location == line.range.upperBound,
              !styler.isHidden(line: line.index), map.table(containing: line.index) == nil else { return false }
        let typed = line.text.trimmingCharacters(in: .whitespaces)
        guard typed.count >= 3, typed.hasPrefix("|"), typed.hasSuffix("|"), !typed.hasSuffix("\\|") else { return false }
        let cells = MarkdownTable.cells(in: line.text).map(\.text)
        guard !cells.isEmpty, MarkdownTable.alignments(inDelimiter: line.text) == nil else { return false }
        // Under another table's last row the header would read as one more of its rows.
        if line.index > 0, map.table(containing: line.index - 1) != nil { return false }
        let table = MarkdownTable(rows: [cells, Array(repeating: "", count: cells.count)], alignments: Array(repeating: .none, count: cells.count))
        let text = table.lines().joined(separator: "\n") + (line.range.upperBound >= markdownText.length ? "\n" : "")
        guard replace(line.range, with: text) else { return false }
        placeCaret(inTableAt: line.index, row: 1, column: 0)
        return true
    }

    // MARK: Commands

    /// A new table, three columns by a header and two rows, on lines of its own at the caret
    /// (in place of an empty line, else under the caret's line), the caret in its first cell.
    @discardableResult
    func tableInsert() -> Bool {
        let selection = markdownSelection
        let map = styler.blockMap
        guard let line = map.line(at: selection.upperBound), !selectionIsInTable, map.table(containing: line.index) == nil,
              !styler.isHidden(line: line.index) else { return false }
        switch line.kind { case .fenceOpen, .fenceInside: return false; default: break }
        var text = MarkdownTable(columns: 3, bodyRows: 2).lines().joined(separator: "\n")
        var range = NSRange(location: line.range.upperBound, length: 0)
        var first = line.index + 1
        let empty = line.text.allSatisfy { $0 == " " || $0 == "\t" }
        if empty, !(line.index > 0 && map.table(containing: line.index - 1) != nil) {
            range = line.range
            first = line.index
        } else {
            text = "\n" + text
        }
        if range.upperBound >= markdownText.length { text += "\n" }
        guard replace(range, with: text) else { return false }
        placeCaret(inTableAt: first, row: 0, column: 0)
        return true
    }

    /// A new empty row over or under the caret's (never over the header), the caret in it.
    @discardableResult
    func tableAddRow(above: Bool) -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return false }
        var model = source.model
        let at = above ? max(1, row) : row + 1
        model.insertRow(at: at)
        if writeTable(source.span, lines: model.lines()) { placeCaret(inTableAt: source.span.first, row: at, column: column) }
        return true
    }

    /// A new empty column left or right of the caret's, the caret in it on the same row.
    @discardableResult
    func tableAddColumn(left: Bool) -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return false }
        var model = source.model
        let at = left ? column : column + 1
        model.insertColumn(at: at)
        if writeTable(source.span, lines: model.lines()) { placeCaret(inTableAt: source.span.first, row: row, column: at) }
        return true
    }

    /// Removes the caret's row. The header cannot go (a table has one); false there.
    @discardableResult
    func tableDeleteRow() -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return false }
        var model = source.model
        guard model.deleteRow(row) else { return false }
        if writeTable(source.span, lines: model.lines()) {
            placeCaret(inTableAt: source.span.first, row: min(row, model.rows.count - 1), column: column)
        }
        return true
    }

    /// Removes the caret's column; the last column takes the table with it.
    @discardableResult
    func tableDeleteColumn() -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return false }
        var model = source.model
        guard model.deleteColumn(column) else { return tableDelete() }
        if writeTable(source.span, lines: model.lines()) {
            placeCaret(inTableAt: source.span.first, row: row, column: min(column, model.columnCount - 1))
        }
        return true
    }

    @discardableResult
    func tableAlign(_ alignment: MarkdownTable.Alignment) -> Bool {
        guard let (source, row, column) = tableCellUnderCaret else { return false }
        let offset = source.editRange(row: row, column: column).map { markdownSelection.location - $0.location }
        var model = source.model
        // Chosen again, an alignment is taken off.
        model.setAlignment(source.alignment(column: column) == alignment ? .none : alignment, column: column)
        if writeTable(source.span, lines: model.lines()) { placeCaret(inTableAt: source.span.first, row: row, column: column, offset: offset) }
        return true
    }

    /// Removes the table the caret is in (or the one a selection covers), with its line.
    @discardableResult
    func tableDelete() -> Bool {
        guard let line = styler.blockMap.line(at: markdownSelection.location), let source = tableSource(atLine: line.index) else { return false }
        let lines = styler.blockMap.lines
        func isBlank(_ index: Int) -> Bool {
            index >= 0 && index < lines.count && lines[index].text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        var range = NSRange(location: source.start, length: source.end - source.start)
        var caret = source.start
        if source.end >= markdownText.length {
            // The table ends the note: its line goes when the one before is empty and can take the caret.
            if isBlank(source.span.first - 1) { range = NSRange(location: source.start - 1, length: range.length + 1); caret = source.start - 1 }
        } else if isBlank(source.span.last + 1) {
            range.length += 1
        } else if isBlank(source.span.first - 1) {
            // Text follows at once: the caret takes the empty line above, not the start of that text.
            range.length += 1
            caret = source.start - 1
        }
        // Else text on both sides: the table's line stays, empty, for the caret.
        if replace(range, with: "") { markdownSelection = NSRange(location: min(caret, markdownText.length), length: 0) }
        return true
    }
}

// MARK: - The commands as the menus send them, and moving up and down the grid

extension MarkdownTextView {
    private func tableCommand(_ done: Bool) {
        #if canImport(AppKit)
        if !done { NSSound.beep() }
        #endif
    }

    @objc func insertTable(_ sender: Any?) { tableCommand(tableInsert()) }
    @objc func addTableRowAbove(_ sender: Any?) { tableCommand(tableAddRow(above: true)) }
    @objc func addTableRowBelow(_ sender: Any?) { tableCommand(tableAddRow(above: false)) }
    @objc func addTableColumnLeft(_ sender: Any?) { tableCommand(tableAddColumn(left: true)) }
    @objc func addTableColumnRight(_ sender: Any?) { tableCommand(tableAddColumn(left: false)) }
    @objc func deleteTableRow(_ sender: Any?) { tableCommand(tableDeleteRow()) }
    @objc func deleteTableColumn(_ sender: Any?) { tableCommand(tableDeleteColumn()) }
    @objc func alignTableColumnLeft(_ sender: Any?) { tableCommand(tableAlign(.left)) }
    @objc func alignTableColumnCenter(_ sender: Any?) { tableCommand(tableAlign(.center)) }
    @objc func alignTableColumnRight(_ sender: Any?) { tableCommand(tableAlign(.right)) }
    @objc func deleteTable(_ sender: Any?) { tableCommand(tableDelete()) }

    /// ↑ or ↓ with the caret in a table: to the line above or below within a wrapped cell, then
    /// the cell over or under it, then out of the table (↓ from the last row of a table that
    /// ends the note makes the line to go to). False when the caret is not in a table.
    func tableMoveVertically(_ delta: Int) -> Bool {
        let caret = markdownSelection
        let map = styler.blockMap
        guard caret.length == 0, let line = map.line(at: caret.location), let span = styler.gridTable(atLine: line.index) else { return false }
        if let target = overlays.tableOffset(from: caret.location, movingBy: delta, table: span) {
            markdownSelection = NSRange(location: target, length: 0)
            return true
        }
        let source = TableSource(span, in: map)
        if delta > 0 {
            if span.last + 1 >= map.lines.count {
                guard replace(NSRange(location: source.end, length: 0), with: "\n") else { return true }
            }
            markdownSelection = NSRange(location: min(source.end + 1, markdownText.length), length: 0)
        } else if span.first > 0 {
            markdownSelection = NSRange(location: source.start - 1, length: 0)
        }
        return true
    }

    /// ↑ or ↓ that left the caret where it was although a table lies that way: on the note's
    /// empty last line under a table TextKit finds no line above to go to (that line lives in
    /// the last row's own layout fragment, a hairline). Go into the table's nearest row.
    func stepIntoTable(_ delta: Int) -> Bool {
        let caret = markdownSelection
        let map = styler.blockMap
        guard caret.length == 0, let line = map.line(at: caret.location) else { return false }
        let next = line.index + delta
        guard next >= 0, next < map.lines.count, let span = styler.gridTable(atLine: next), !span.contains(line.index),
              let target = overlays.tableEntry(table: span, fromTop: delta > 0, leaving: caret.location) else { return false }
        markdownSelection = NSRange(location: target, length: 0)
        return true
    }

    /// After ↑ or ↓ has carried the caret onto a table from outside it, where the toolkit put
    /// it is by the hidden source and means nothing: move it to the cell under the place it left.
    func enterTable(from before: NSRange, movingDown: Bool) {
        let caret = markdownSelection
        let map = styler.blockMap
        guard caret.length == 0, before.length == 0, let line = map.line(at: caret.location), let span = styler.gridTable(atLine: line.index),
              let was = map.line(at: before.location), !span.contains(was.index) else { return }
        if let target = overlays.tableEntry(table: span, fromTop: movingDown, leaving: before.location) {
            markdownSelection = NSRange(location: target, length: 0)
        }
    }
}
