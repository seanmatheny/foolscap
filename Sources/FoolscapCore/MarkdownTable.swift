import Foundation

/// A pipe table as the file holds it: a header line, a delimiter line (`| --- | :-: |`) and body
/// lines, each a run of cells between unescaped `|`s. The editor shows it as a grid drawn over
/// these lines (`TableLayout`, `TableGridView`); everything here is pure text, so the rules for
/// what a cell is and how a row is written live in one place and are tested without a view.
///
/// Rows are numbered as the grid shows them: 0 is the header, 1… the body. The delimiter is
/// line 1 of the table and no row (`line(ofRow:)`, `row(ofLine:)`).
public struct MarkdownTable: Equatable, Sendable {
    public enum Alignment: String, Equatable, Sendable, CaseIterable {
        case none, left, center, right
    }

    /// One cell of one line, in UTF-16 offsets within that line.
    public struct Cell: Equatable, Sendable {
        /// Everything between the two pipes.
        public var raw: NSRange
        /// What the grid shows and where the caret may rest: `raw` without its leading spaces and
        /// without one trailing space (the pad `| a |` is written with). A second trailing space
        /// stays in, so one just typed keeps the caret after it. An empty cell is the point after
        /// its first pad space.
        public var edit: NSRange
        /// The cell's text, trimmed, as written (a `\|` stays escaped).
        public var text: String
    }

    /// The cells' texts, the header first.
    public var rows: [[String]]
    public var alignments: [Alignment]

    public var columnCount: Int { max(alignments.count, rows.map(\.count).max() ?? 0) }

    public init(rows: [[String]], alignments: [Alignment]) {
        self.rows = rows
        self.alignments = alignments
    }

    /// A new table, every cell empty.
    public init(columns: Int, bodyRows: Int) {
        let columns = max(1, columns)
        rows = Array(repeating: Array(repeating: "", count: columns), count: 1 + max(0, bodyRows))
        alignments = Array(repeating: .none, count: columns)
    }

    /// The table these lines make (header, delimiter, body), or nil when they make none.
    public init?(lines: [String]) {
        guard lines.count >= 2 else { return nil }
        let header = Self.cells(in: lines[0])
        guard !header.isEmpty, let alignments = Self.alignments(inDelimiter: lines[1]), alignments.count == header.count else { return nil }
        self.alignments = alignments
        rows = [header.map(\.text)] + lines.dropFirst(2).map { Self.cells(in: $0).map(\.text) }
    }

    // MARK: Reading a line

    private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }

    /// Where the line's cell-dividing pipes are: every `|` not behind a backslash.
    private static func pipes(in ns: NSString) -> [Int] {
        var out: [Int] = []
        var i = 0
        let n = ns.length
        while i < n {
            let c = ns.character(at: i)
            if c == 0x5C { i += 2; continue }
            if c == 0x7C { out.append(i) }
            i += 1
        }
        return out
    }

    public static func hasPipe(_ line: String) -> Bool {
        line.utf16.contains(0x7C) && !pipes(in: line as NSString).isEmpty
    }

    /// The cells of a row. The outer pipes are optional (`a | b` is two cells, as is `| a | b |`);
    /// a line with no pipe has none.
    public static func cells(in line: String) -> [Cell] {
        let ns = line as NSString
        var bars = pipes(in: ns)
        guard !bars.isEmpty else { return [] }
        var firstInk = 0
        while firstInk < ns.length, isSpace(ns.character(at: firstInk)) { firstInk += 1 }
        var start = 0
        if bars[0] == firstInk {
            start = firstInk + 1
            bars.removeFirst()
        }
        var spans: [NSRange] = []
        for bar in bars {
            spans.append(NSRange(location: start, length: bar - start))
            start = bar + 1
        }
        // What follows the last pipe is a cell only when something is written there.
        var rest = start
        while rest < ns.length, isSpace(ns.character(at: rest)) { rest += 1 }
        if rest < ns.length { spans.append(NSRange(location: start, length: ns.length - start)) }
        return spans.map { cell(ns, $0) }
    }

    private static func cell(_ ns: NSString, _ raw: NSRange) -> Cell {
        var lead = 0
        while lead < raw.length, isSpace(ns.character(at: raw.location + lead)) { lead += 1 }
        guard lead < raw.length else {
            return Cell(raw: raw, edit: NSRange(location: raw.location + min(1, raw.length), length: 0), text: "")
        }
        var end = raw.location + raw.length
        if isSpace(ns.character(at: end - 1)) { end -= 1 }
        let edit = NSRange(location: raw.location + lead, length: end - raw.location - lead)
        return Cell(raw: raw, edit: edit, text: ns.substring(with: raw).trimmingCharacters(in: .whitespaces))
    }

    /// The column alignments a delimiter line gives, or nil when the line is not one: every cell
    /// dashes, with a colon at either end to align.
    public static func alignments(inDelimiter line: String) -> [Alignment]? {
        let cells = cells(in: line)
        guard !cells.isEmpty else { return nil }
        var out: [Alignment] = []
        for cell in cells {
            var dashes = Substring(cell.text)
            let left = dashes.hasPrefix(":")
            if left { dashes = dashes.dropFirst() }
            let right = dashes.hasSuffix(":")
            if right { dashes = dashes.dropLast() }
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            out.append(left && right ? .center : right ? .right : left ? .left : .none)
        }
        return out
    }

    // MARK: Writing

    /// A row as the app writes it: one space either side of each cell, two in an empty one (the
    /// caret sits between them).
    public static func row(_ cells: [String]) -> String {
        let cells = cells.isEmpty ? [""] : cells
        return "|" + cells.map { $0.isEmpty ? "  " : " \($0) " }.joined(separator: "|") + "|"
    }

    public static func delimiter(_ alignments: [Alignment]) -> String {
        row(alignments.map {
            switch $0 {
            case .none: return "---"
            case .left: return ":--"
            case .center: return ":-:"
            case .right: return "--:"
            }
        })
    }

    /// Text made safe to sit in a cell: a bare `|` escaped, line breaks turned to spaces.
    public static func escapeCell(_ text: String) -> String {
        var out = ""
        var escaped = false
        for ch in text {
            if ch == "\n" || ch == "\r" || ch == "\r\n" { out.append(" "); escaped = false; continue }
            if ch == "|", !escaped { out.append("\\") }
            escaped = ch == "\\" && !escaped
            out.append(ch)
        }
        return out
    }

    /// The table's lines, every row filled out to the full count of columns.
    public func lines() -> [String] {
        let n = max(1, columnCount)
        func filled(_ row: [String]) -> [String] { row + Array(repeating: "", count: max(0, n - row.count)) }
        let aligns = alignments + Array(repeating: Alignment.none, count: max(0, n - alignments.count))
        guard let header = rows.first else { return [] }
        return [Self.row(filled(header)), Self.delimiter(aligns)] + rows.dropFirst().map { Self.row(filled($0)) }
    }

    /// The table's line (0 the header, 1 the delimiter) that grid row `row` is written on.
    public static func line(ofRow row: Int) -> Int { row == 0 ? 0 : row + 1 }

    /// The grid row written on the table's line `line`; nil for the delimiter.
    public static func row(ofLine line: Int) -> Int? { line == 0 ? 0 : line == 1 ? nil : line - 1 }

    // MARK: Editing

    private mutating func square() {
        let n = max(1, columnCount)
        rows = rows.map { $0 + Array(repeating: "", count: max(0, n - $0.count)) }
        alignments += Array(repeating: .none, count: max(0, n - alignments.count))
    }

    /// An empty body row before grid row `row` (1 puts it first, `rows.count` last).
    public mutating func insertRow(at row: Int) {
        square()
        rows.insert(Array(repeating: "", count: columnCount), at: min(max(1, row), rows.count))
    }

    /// Removes a body row; the header stays.
    @discardableResult
    public mutating func deleteRow(_ row: Int) -> Bool {
        guard row >= 1, row < rows.count else { return false }
        square()
        rows.remove(at: row)
        return true
    }

    public mutating func insertColumn(at column: Int) {
        square()
        let at = min(max(0, column), columnCount)
        rows = rows.map { var r = $0; r.insert("", at: at); return r }
        alignments.insert(.none, at: at)
    }

    /// Removes a column; the last one stays.
    @discardableResult
    public mutating func deleteColumn(_ column: Int) -> Bool {
        square()
        guard columnCount > 1, column >= 0, column < columnCount else { return false }
        rows = rows.map { var r = $0; r.remove(at: column); return r }
        alignments.remove(at: column)
        return true
    }

    public mutating func setAlignment(_ alignment: Alignment, column: Int) {
        square()
        guard column >= 0, column < alignments.count else { return }
        alignments[column] = alignment
    }
}
