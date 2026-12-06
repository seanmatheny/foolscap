import Testing
import AppKit
@testable import FoolscapCore
@testable import FoolscapStore
@testable import FoolscapEditor

@MainActor
private func makeView(_ text: String, caret: Int? = nil) -> (MarkdownTextView, NoteDocument) {
    let doc = NoteDocument(path: "Daily/2026-09-30.md", url: URL(fileURLWithPath: "/nonexistent/Daily/2026-09-30.md"), day: DayKey("2026-09-30"))
    doc.setText(text)
    FoldMemory.defaults = UserDefaults(suiteName: "foolscap-table-tests-\(UUID().uuidString)")!
    let view = MarkdownTextView(document: doc, palette: EditorPalette(theme: .classicBlack))
    view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    if let caret { view.setSelectedRange(NSRange(location: caret, length: 0)) }
    return (view, doc)
}

/// Header `a b` at 0, its cells' text at 2 and 6; the delimiter at 10; row `1 2` at 24, its
/// cells' text at 26 and 30; the empty last line at 34.
private let table = "| a | b |\n| --- | --- |\n| 1 | 2 |\n"

private func type(_ view: MarkdownTextView, _ text: String) {
    view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
}

@Suite @MainActor struct TableKeysTests {
    @Test func tabGoesAcrossThenDownAndMakesARowFromTheLastCell() {
        let (view, doc) = makeView(table, caret: 3)
        view.insertTab(nil)
        #expect(view.selectedRange().location == 7)
        view.insertTab(nil)
        #expect(view.selectedRange().location == 27)
        view.insertTab(nil)
        #expect(view.selectedRange().location == 31)
        view.insertTab(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n| 1 | 2 |\n|  |  |\n")
        #expect(view.selectedRange().location == 36)
        view.insertBacktab(nil)
        #expect(view.selectedRange().location == 31)
        view.insertBacktab(nil)
        view.insertBacktab(nil)
        #expect(view.selectedRange().location == 7)
    }

    @Test func returnGoesDownAndMakesARowFromTheLastRow() {
        let (view, doc) = makeView(table, caret: 3)
        view.insertNewline(nil)
        #expect(doc.text == table)
        #expect(view.selectedRange().location == 27)
        view.insertNewline(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n| 1 | 2 |\n|  |  |\n")
        #expect(view.selectedRange().location == 36)
    }

    @Test func returnOnAnEmptyLastRowEndsTheTable() {
        let (view, doc) = makeView("| a | b |\n| --- | --- |\n| 1 | 2 |\n|  |  |\n", caret: 36)
        view.insertNewline(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n| 1 | 2 |\n\n")
        #expect(view.selectedRange().location == 34)
        #expect(view.styler.blockMap.tables == [BlockMap.TableSpan(first: 0, last: 2)])
    }

    @Test func commandReturnMakesARowUnderTheCaretsAndStillTicksATaskElsewhere() {
        let (view, doc) = makeView(table, caret: 3)
        view.toggleTaskDone(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n|  |  |\n| 1 | 2 |\n")
        #expect(view.selectedRange().location == 26)
        let (other, task) = makeView("- [ ] call", caret: 8)
        other.toggleTaskDone(nil)
        #expect(task.text == "- [x] call")
    }

    @Test func returnAfterATypedHeaderMakesTheTable() {
        let (view, doc) = makeView("| Item | Owner |", caret: 16)
        view.insertNewline(nil)
        #expect(doc.text == "| Item | Owner |\n| --- | --- |\n|  |  |\n")
        #expect(view.selectedRange().location == 33)
        #expect(view.styler.blockMap.tables.count == 1)
    }

    @Test func aTypedPipeIsEscaped() {
        let (view, doc) = makeView(table, caret: 3)
        type(view, "|")
        #expect(doc.text.hasPrefix("| a\\| | b |\n"))
        #expect(view.selectedRange().location == 5)
        #expect(view.styler.blockMap.tables == [BlockMap.TableSpan(first: 0, last: 2)])
    }

    @Test func deletingNeverEatsAPipe() {
        let (view, doc) = makeView(table, caret: 2)
        view.deleteBackward(nil)
        #expect(doc.text == table)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.deleteForward(nil)
        #expect(doc.text == table)
        // Inside the cell it deletes as anywhere.
        view.deleteBackward(nil)
        #expect(doc.text == "|  | b |\n| --- | --- |\n| 1 | 2 |\n")
        #expect(view.selectedRange().location == 2)
        // And the empty cell holds on to its pad spaces.
        view.deleteBackward(nil)
        view.deleteForward(nil)
        #expect(doc.text == "|  | b |\n| --- | --- |\n| 1 | 2 |\n")
        type(view, "x")
        #expect(doc.text == "| x | b |\n| --- | --- |\n| 1 | 2 |\n")
    }

    @Test func aSpaceTypedAtACellsEndStays() {
        let (view, doc) = makeView(table, caret: 3)
        type(view, " ")
        #expect(doc.text.hasPrefix("| a  | b |\n"))
        #expect(view.selectedRange().location == 4)
        type(view, "c")
        #expect(doc.text.hasPrefix("| a c | b |\n"))
    }

    @Test func theLineUnderATableIsNotJoinedOntoIt() {
        let (view, doc) = makeView(table + "after", caret: 34)
        view.deleteBackward(nil)
        #expect(doc.text == table + "after")
    }
}

@Suite @MainActor struct TableCaretTests {
    @Test func theCaretRestsOnlyInCells() {
        let (view, _) = makeView(table, caret: 0)
        #expect(view.selectedRange().location == 2)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.moveRight(nil)
        #expect(view.selectedRange().location == 6)
        view.moveRight(nil)
        view.moveRight(nil)
        // Over the delimiter into the first row.
        #expect(view.selectedRange().location == 26)
        view.moveLeft(nil)
        #expect(view.selectedRange().location == 7)
        view.setSelectedRange(NSRange(location: 31, length: 0))
        view.moveRight(nil)
        #expect(view.selectedRange().location == 34)
        view.moveLeft(nil)
        #expect(view.selectedRange().location == 31)
        // A jump onto the delimiter's line lands in a cell all the same.
        view.setSelectedRange(NSRange(location: 15, length: 0))
        #expect(view.tableCellUnderCaret != nil)
    }

    @Test func upAndDownGoByTheGrid() {
        let (view, _) = makeView(table, caret: 3)
        view.moveDown(nil)
        #expect(view.tableCellUnderCaret?.row == 1)
        #expect(view.tableCellUnderCaret?.column == 0)
        view.moveDown(nil)
        #expect(view.selectedRange().location == 34)
        view.setSelectedRange(NSRange(location: 31, length: 0))
        view.moveUp(nil)
        #expect(view.tableCellUnderCaret?.row == 0)
        #expect(view.tableCellUnderCaret?.column == 1)
        // The table heads the note: there is nowhere further up.
        view.moveUp(nil)
        #expect(view.tableCellUnderCaret?.row == 0)
    }

    @Test func aSelectionKeepsToOneCellOrTakesTheTableWhole() {
        let (view, _) = makeView(table + "after", caret: 2)
        view.setSelectedRange(NSRange(location: 2, length: 1))
        #expect(view.selectedRange() == NSRange(location: 2, length: 1))
        // Dragged on into the next cell: it stays in the cell it began in.
        view.setSelectedRange(NSRange(location: 2, length: 5))
        #expect(view.selectedRange() == NSRange(location: 2, length: 1))
        // Reaching in from the line under the table: the whole table.
        view.setSelectedRange(NSRange(location: 36, length: 0))
        view.setSelectedRange(NSRange(location: 30, length: 8))
        #expect(view.selectedRange() == NSRange(location: 0, length: 38))
    }

    @Test func aPictureDoesNotLandBetweenRows() {
        let (view, _) = makeView("intro\n" + table + "after")
        #expect(!view.blockMayLand(atGap: 2))
        #expect(!view.blockMayLand(atGap: 3))
        #expect(view.blockMayLand(atGap: 4))
    }
}

@Suite @MainActor struct TableCommandTests {
    @Test func insertTableOnAnEmptyLine() {
        let (view, doc) = makeView("", caret: 0)
        view.insertTable(nil)
        #expect(doc.text == "|  |  |  |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |\n")
        #expect(view.selectedRange().location == 2)
        type(view, "Item")
        view.insertTab(nil)
        type(view, "Owner")
        #expect(doc.text.hasPrefix("| Item | Owner |  |\n"))
    }

    @Test func insertTableUnderALineOfText() {
        let (view, doc) = makeView("Shopping", caret: 8)
        view.insertTable(nil)
        #expect(doc.text == "Shopping\n|  |  |  |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |\n")
        #expect(view.selectedRange().location == 11)
    }

    @Test func columnsAreAddedAndRemoved() {
        let (view, doc) = makeView(table, caret: 3)
        view.addTableColumnRight(nil)
        #expect(doc.text == "| a |  | b |\n| --- | --- | --- |\n| 1 |  | 2 |\n")
        #expect(view.selectedRange().location == 6)
        view.deleteTableColumn(nil)
        #expect(doc.text == table)
        // The caret goes to the column that took the removed one's place.
        #expect(view.selectedRange().location == 7)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.addTableColumnLeft(nil)
        #expect(doc.text == "|  | a | b |\n| --- | --- | --- |\n|  | 1 | 2 |\n")
        #expect(view.selectedRange().location == 2)
        view.deleteTableColumn(nil)
        view.deleteTableColumn(nil)
        #expect(doc.text == "| b |\n| --- |\n| 2 |\n")
        // The last column takes the table with it.
        view.deleteTableColumn(nil)
        #expect(doc.text == "")
    }

    @Test func rowsAreAddedAndRemoved() {
        let (view, doc) = makeView(table, caret: 27)
        view.addTableRowAbove(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n|  |  |\n| 1 | 2 |\n")
        #expect(view.selectedRange().location == 26)
        view.deleteTableRow(nil)
        #expect(doc.text == table)
        view.deleteTableRow(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n")
        #expect(view.selectedRange().location == 3)
        // The header cannot go.
        view.deleteTableRow(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n")
    }

    @Test func aColumnIsAlignedAndTheSameChoiceAgainTakesItOff() {
        let (view, doc) = makeView(table, caret: 7)
        view.alignTableColumnRight(nil)
        #expect(doc.text == "| a | b |\n| --- | --: |\n| 1 | 2 |\n")
        #expect(view.selectedRange().location == 7)
        view.alignTableColumnCenter(nil)
        #expect(doc.text == "| a | b |\n| --- | :-: |\n| 1 | 2 |\n")
        view.alignTableColumnCenter(nil)
        #expect(doc.text == table)
    }

    @Test func deleteTableTakesItsLinesAndLeavesTheRest() {
        let (view, doc) = makeView("intro\n" + table + "after", caret: 9)
        view.deleteTable(nil)
        // Text on both sides: the table's line stays, empty, and holds the caret.
        #expect(doc.text == "intro\n\nafter")
        #expect(view.selectedRange().location == 6)
    }

    @Test func deleteTableLeavesTheCaretOnAnEmptyLine() {
        // An empty line under the table takes the caret.
        var (view, doc) = makeView("intro\n" + table + "\nafter", caret: 9)
        view.deleteTable(nil)
        #expect(doc.text == "intro\n\nafter")
        #expect(view.selectedRange().location == 6)
        // Text straight under it, an empty line above: the caret goes up to that line.
        (view, doc) = makeView("intro\n\n" + table + "after", caret: 10)
        view.deleteTable(nil)
        #expect(doc.text == "intro\n\nafter")
        #expect(view.selectedRange().location == 6)
        // A table that ends the note under a line of text leaves an empty last line.
        (view, doc) = makeView("intro\n| a | b |\n| --- | --- |\n| 1 | 2 |", caret: 9)
        view.deleteTable(nil)
        #expect(doc.text == "intro\n")
        #expect(view.selectedRange().location == 6)
        // Under an empty line, that line is the note's last.
        (view, doc) = makeView("intro\n\n| a | b |\n| --- | --- |\n| 1 | 2 |", caret: 10)
        view.deleteTable(nil)
        #expect(doc.text == "intro\n")
        #expect(view.selectedRange().location == 6)
    }

    @Test func aTableThatEndsTheNoteKeepsALineAfterIt() {
        let (view, doc) = makeView("| a | b |\n| --- | --- |\n| 1 | 2 |", caret: 27)
        view.insertNewline(nil)
        #expect(doc.text == "| a | b |\n| --- | --- |\n| 1 | 2 |\n|  |  |\n")
    }

    @Test func pastedTextGoesIntoTheCellOnOneLine() {
        let (view, doc) = makeView(table, caret: 3)
        view.insertMarkdown("x|y\nz", ownLine: false)
        #expect(doc.text.hasPrefix("| ax\\|y z | b |\n"))
        // A block goes under the table.
        view.insertMarkdown("---", ownLine: true)
        #expect(doc.text.hasSuffix("| 1 | 2 |\n---\n"))
    }
}

@Suite @MainActor struct TableLayoutTests {
    private func layout(_ text: String, width: CGFloat) -> (TableLayout, TableSource, CGFloat) {
        let (view, _) = makeView(text)
        let map = view.styler.blockMap
        let source = TableSource(map.tables[0], in: map)
        return (TableLayout(source: source, width: width, styler: view.styler, selection: nil, reusing: nil), source, view.palette.pitch)
    }

    private let long = "| Name | Notes |\n| --- | --- |\n| Ada | wrote the first programme for a machine that was never built in her lifetime |\n"

    @Test func aTableNeverPassesTheColumnAndWrappedRowsAreWholeLines() {
        let (narrow, _, pitch) = layout(long, width: 348)
        #expect(narrow.size.width <= 348)
        #expect(narrow.rowHeight(0) == pitch)
        #expect(narrow.rowHeight(1) > pitch)
        #expect((narrow.rowHeight(1) / pitch).rounded() * pitch == narrow.rowHeight(1))
        let (wide, _, _) = layout(long, width: 2000)
        #expect(wide.rowHeight(1) == pitch)
        #expect(wide.size.width < 2000)
        #expect(wide.rowCount == 2)
        #expect(wide.columnCount == 2)
    }

    @Test func aPlaceInACellAndItsPointAnswerEachOther() {
        let (grid, source, _) = layout(long, width: 348)
        let cell = source.editRange(row: 1, column: 1)!
        for offset in [cell.location, cell.location + 7, cell.upperBound] {
            let caret = grid.caretRect(for: offset)!
            #expect(grid.cell(at: CGPoint(x: caret.minX + 0.5, y: caret.midY)).map { [$0.row, $0.column] } == [1, 1])
            #expect(grid.offset(at: CGPoint(x: caret.minX + 0.5, y: caret.midY)) == offset)
        }
        // The delimiter and the pipes are no place for a caret.
        #expect(grid.caretRect(for: source.rows[0].start) == nil)
    }

    @Test func downAWrappedCellGoesLineByLineThenLeavesTheTable() {
        let (grid, source, _) = layout(long, width: 348)
        let cell = source.editRange(row: 1, column: 1)!
        let first = grid.caretRect(for: cell.location)!
        let next = grid.offset(from: cell.location, movingBy: 1)!
        #expect(grid.caretRect(for: next)!.minY > first.minY)
        #expect(source.position(of: next).map { [$0.row, $0.column] } == [1, 1])
        #expect(grid.offset(from: cell.upperBound, movingBy: 1) == nil)
        // From the header, down is the row under it; up is out.
        let header = source.editRange(row: 0, column: 0)!
        #expect(grid.offset(from: header.location, movingBy: 1).flatMap { source.position(of: $0)?.row } == 1)
        #expect(grid.offset(from: header.location, movingBy: -1) == nil)
    }

    @Test func rowsShortOfTheirCellsAreDrawnOut() {
        let (grid, source, _) = layout("| a | b | c |\n| --- | --- | --- |\n| 1 |\n", width: 600)
        #expect(grid.columnCount == 3)
        #expect(source.editRange(row: 1, column: 2) == nil)
        #expect(grid.offset(at: CGPoint(x: grid.cellRect(row: 1, column: 2).midX, y: grid.cellRect(row: 1, column: 2).midY)) == nil)
    }
}

/// A table straight under text keeps a ruled line clear above its grid (2026-12-06: the grid's top
/// rule sat on the heading's descenders); after a blank line it needs none.
@Suite @MainActor struct TableGapTests {
    private func headerHeight(_ view: MarkdownTextView, _ doc: NoteDocument, line: Int) -> CGFloat {
        let range = view.styler.blockMap.lines[line].range
        let ps = doc.textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        return ps?.maximumLineHeight ?? -1
    }

    @Test func aTableUnderAHeadingReservesALineAboveItsGrid() {
        let (view, doc) = makeView("## People\n" + table)
        let pitch = view.palette.pitch
        let span = view.styler.blockMap.tables[0]
        #expect(view.styler.tableLeadingGap(span) == pitch)
        #expect(headerHeight(view, doc, line: 1) == 1 + pitch)
    }

    @Test func aTableAfterABlankLineOrAtTheTopHasNoGap() {
        let (v1, d1) = makeView("## People\n\n" + table)
        #expect(v1.styler.tableLeadingGap(v1.styler.blockMap.tables[0]) == 0)
        #expect(headerHeight(v1, d1, line: 2) == 1)
        let (v2, _) = makeView(table)
        #expect(v2.styler.tableLeadingGap(v2.styler.blockMap.tables[0]) == 0)
    }

    @Test func theGapComesAndGoesWithTheBlankLineAbove() {
        let (view, doc) = makeView("## People\n\n" + table, caret: 10)
        let pitch = view.palette.pitch
        view.deleteBackward(nil)   // joins the blank line onto the heading
        #expect(doc.text == "## People\n" + table)
        #expect(headerHeight(view, doc, line: 1) == 1 + pitch)
        view.insertNewline(nil)
        #expect(headerHeight(view, doc, line: 2) == 1)
    }
}
