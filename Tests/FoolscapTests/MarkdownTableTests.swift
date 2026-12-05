import Testing
import Foundation
@testable import FoolscapCore

@Suite struct MarkdownTableTests {
    @Test func cellsAreWhatLiesBetweenUnescapedPipes() {
        let cells = MarkdownTable.cells(in: "| a | b |")
        #expect(cells.map(\.text) == ["a", "b"])
        #expect(cells.map(\.edit) == [NSRange(location: 2, length: 1), NSRange(location: 6, length: 1)])
        // The outer pipes are optional.
        let bare = MarkdownTable.cells(in: "a | b")
        #expect(bare.map(\.text) == ["a", "b"])
        #expect(bare.map(\.edit) == [NSRange(location: 0, length: 1), NSRange(location: 4, length: 1)])
        // An escaped pipe is text.
        #expect(MarkdownTable.cells(in: "| a \\| b | c |").map(\.text) == ["a \\| b", "c"])
        #expect(MarkdownTable.cells(in: "no pipes here").isEmpty)
        #expect(!MarkdownTable.hasPipe("only \\| escaped"))
    }

    @Test func theCaretsRangeKeepsATypedSpaceAndAnEmptyCellIsAPoint() {
        // One pad space goes; a second, just typed, stays so the caret can sit after it.
        #expect(MarkdownTable.cells(in: "| a  |")[0].edit == NSRange(location: 2, length: 2))
        // An empty cell is the point between its two pad spaces.
        #expect(MarkdownTable.cells(in: "|  |")[0].edit == NSRange(location: 2, length: 0))
        #expect(MarkdownTable.cells(in: "||b|")[0].edit == NSRange(location: 1, length: 0))
        #expect(MarkdownTable.cells(in: "|a|b|").map(\.edit) == [NSRange(location: 1, length: 1), NSRange(location: 3, length: 1)])
    }

    @Test func delimiterLinesGiveAlignments() {
        #expect(MarkdownTable.alignments(inDelimiter: "| --- | :-: | --: | :-- |") == [.none, .center, .right, .left])
        #expect(MarkdownTable.alignments(inDelimiter: "|---|---|") == [.none, .none])
        #expect(MarkdownTable.alignments(inDelimiter: "| a | b |") == nil)
        #expect(MarkdownTable.alignments(inDelimiter: "---") == nil)
        #expect(MarkdownTable.alignments(inDelimiter: "| --- | :: |") == nil)
        #expect(MarkdownTable.delimiter([.left, .center, .right, .none]) == "| :-- | :-: | --: | --- |")
    }

    @Test func linesRoundTripAndRaggedRowsAreFilledOut() {
        let lines = ["| a | b |", "| :-- | --: |", "| 1 | 2 |"]
        let table = MarkdownTable(lines: lines)
        #expect(table?.rows == [["a", "b"], ["1", "2"]])
        #expect(table?.lines() == lines)
        let ragged = MarkdownTable(lines: ["| a | b |", "| --- | --- |", "| 1 |"])
        #expect(ragged?.lines() == ["| a | b |", "| --- | --- |", "| 1 |  |"])
        #expect(MarkdownTable(lines: ["| a | b |", "| --- |"]) == nil)
        #expect(MarkdownTable(lines: ["| a | b |"]) == nil)
        #expect(MarkdownTable(columns: 2, bodyRows: 1).lines() == ["|  |  |", "| --- | --- |", "|  |  |"])
    }

    @Test func rowsAndColumnsComeAndGo() {
        var table = MarkdownTable(rows: [["a", "b"], ["1", "2"]], alignments: [.none, .right])
        table.insertRow(at: 1)
        #expect(table.rows == [["a", "b"], ["", ""], ["1", "2"]])
        // The header stays.
        let headerGone = table.deleteRow(0), rowGone = table.deleteRow(1)
        #expect(!headerGone)
        #expect(rowGone)
        #expect(table.rows == [["a", "b"], ["1", "2"]])
        table.insertRow(at: 99)
        #expect(table.rows.last == ["", ""])
        table.deleteRow(2)
        table.insertColumn(at: 1)
        #expect(table.rows == [["a", "", "b"], ["1", "", "2"]])
        #expect(table.alignments == [.none, .none, .right])
        let firstGone = table.deleteColumn(0)
        #expect(firstGone)
        #expect(table.rows == [["", "b"], ["", "2"]])
        table.setAlignment(.center, column: 0)
        #expect(table.lines()[1] == "| :-: | --: |")
        // The last column stays.
        let secondGone = table.deleteColumn(0), lastGone = table.deleteColumn(0)
        #expect(secondGone)
        #expect(!lastGone)
        #expect(table.rows == [["b"], ["2"]])
    }

    @Test func textIsMadeSafeForACell() {
        #expect(MarkdownTable.escapeCell("a|b\nc") == "a\\|b c")
        #expect(MarkdownTable.escapeCell("a\\|b") == "a\\|b")
        #expect(MarkdownTable.row(ofLine: 1) == nil)
        #expect(MarkdownTable.row(ofLine: 3) == 2)
        #expect(MarkdownTable.line(ofRow: 2) == 3)
    }
}

@Suite struct TableSpanTests {
    @Test func aTableIsAHeaderADelimiterAndTheRowsUnderIt() {
        let map = BlockMap.scan("intro\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\nafter | all\n")
        #expect(map.tables == [BlockMap.TableSpan(first: 1, last: 3)])
        #expect(map.table(containing: 2)?.first == 1)
        #expect(map.table(containing: 0) == nil)
        #expect(map.table(containing: 5) == nil)
        // A table's lines stay plain: nothing that reads kinds had to learn about tables.
        #expect(map.lines[1].kind == .plain)
    }

    @Test func noDelimiterNoTable() {
        #expect(BlockMap.scan("| a | b |\n| 1 | 2 |\n").tables.isEmpty)
        // The delimiter must have as many cells as the header.
        #expect(BlockMap.scan("| a | b |\n| --- |\n| 1 | 2 |\n").tables.isEmpty)
        #expect(BlockMap.scan("```\n| a | b |\n| --- | --- |\n```\n").tables.isEmpty)
    }

    @Test func aTableEndsAtAnythingThatIsNotARow() {
        let map = BlockMap.scan("| a | b |\n| --- | --- |\n| 1 | 2 |\n# Heading\n| c |\n| --- |\n")
        #expect(map.tables == [BlockMap.TableSpan(first: 0, last: 2), BlockMap.TableSpan(first: 4, last: 5)])
        // A header and its delimiter alone are a table.
        #expect(BlockMap.scan("| a |\n| --- |").tables == [BlockMap.TableSpan(first: 0, last: 1)])
    }
}
