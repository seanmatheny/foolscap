import Foundation
import FoolscapCore
import FoolscapUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// What markdown puts in front of a paragraph's text: a list bullet, a numbered
/// marker, a task mark or a quote mark, after any indent. Pure string work,
/// shared by Return (which continues an item), Tab (which indents one) and the
/// Format menu (which toggles them).
public enum LinePrefix {
    public enum Kind: Equatable, Sendable {
        case bullet(String)
        /// The number and its delimiter, `.` or `)`.
        case numbered(Int, String)
        case task(bullet: String, status: TaskStatus)
        case quote
    }

    public struct Parsed: Equatable, Sendable {
        public var indent: String
        public var kind: Kind
        /// UTF-16 length of the whole prefix: indent, marker and the spaces after it.
        public var length: Int
    }

    // ^(indent)(bullet | number delimiter)(spaces)([mark] spaces)?
    private static let listRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)(?:([-*+])|(\d+)([.)]))([ \t]+)(?:\[([ xX/>])\](?:[ \t]+|$))?"#)
    private static let quoteRegex = try! NSRegularExpression(pattern: #"^>[ ]?"#)
    private static let headingRegex = try! NSRegularExpression(pattern: #"^#{1,6}[ \t]+"#)

    /// One level of list nesting, as CommonMark reads it under a `- ` bullet.
    public static let indentUnit = "  "

    public static func parse(_ line: String) -> Parsed? {
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let m = listRegex.firstMatch(in: line, range: full) {
            let indent = ns.substring(with: m.range(at: 1))
            let markRange = m.range(at: 6)
            if markRange.location != NSNotFound, let status = TaskStatus(mark: Character(ns.substring(with: markRange))) {
                let bullet = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : "-"
                return Parsed(indent: indent, kind: .task(bullet: bullet, status: status), length: m.range.length)
            }
            if m.range(at: 2).location != NSNotFound {
                return Parsed(indent: indent, kind: .bullet(ns.substring(with: m.range(at: 2))), length: m.range.length)
            }
            let number = Int(ns.substring(with: m.range(at: 3))) ?? 1
            return Parsed(indent: indent, kind: .numbered(number, ns.substring(with: m.range(at: 4))), length: m.range.length)
        }
        if let m = quoteRegex.firstMatch(in: line, range: full) {
            return Parsed(indent: "", kind: .quote, length: m.range.length)
        }
        return nil
    }

    /// The marker text for a kind (no indent).
    public static func marker(_ kind: Kind) -> String {
        switch kind {
        case .bullet(let b): return b + " "
        case .numbered(let n, let d): return "\(n)\(d) "
        case .task(let b, let status): return "\(b) [\(status.mark)] "
        case .quote: return "> "
        }
    }

    /// The prefix a new item written after this one starts with: numbers advance,
    /// a new task starts unticked.
    public static func continuation(of p: Parsed) -> String {
        switch p.kind {
        case .numbered(let n, let d): return p.indent + marker(.numbered(n + 1, d))
        case .task(let b, _): return p.indent + marker(.task(bullet: b, status: .notStarted))
        default: return p.indent + marker(p.kind)
        }
    }

    /// How many levels deep an indent is: two spaces, or a tab, each (a lone space rounds up).
    public static func level(of indent: String) -> Int {
        (indent.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } + 1) / 2
    }

    /// One level less indent: a leading tab or up to two spaces go.
    public static func outdented(_ indent: String) -> String {
        if indent.hasPrefix("\t") { return String(indent.dropFirst()) }
        var s = Substring(indent)
        for _ in 0..<indentUnit.count where s.first == " " { s = s.dropFirst() }
        return String(s)
    }

    // ^(indent)(bullet or number, space)?[] or [ ]
    private static let taskShorthandRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(?:([-*+]|\d+[.)]) )?\[ ?\]$"#)

    /// The task prefix (`- [ ] `, keeping any indent and bullet) for the start of a line typed
    /// as `[]` or `[ ]` with or without a bullet, before the space that completes it; nil otherwise.
    public static func taskShorthand(_ typed: String) -> String? {
        let ns = typed as NSString
        guard let m = taskShorthandRegex.firstMatch(in: typed, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let bullet = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : "-"
        return ns.substring(with: m.range(at: 1)) + marker(.task(bullet: bullet, status: .notStarted))
    }

    /// UTF-16 length of a heading marker (`## `) at the start of the line, or 0.
    public static func headingMarkerLength(_ line: String) -> Int {
        headingRegex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))?.range.length ?? 0
    }
}

/// A link shown as text: `<https://…>` alone on its line, the form a preview card is
/// turned into (and back) from its context menu. The address is selectable and copies
/// clean; the angle brackets are syntax, hidden until the caret is on the line.
public enum LinkLine {
    private static let autolinkRegex = try! NSRegularExpression(pattern: #"^([ \t]*)<(https?://[^\s<>]+)>[ \t]*$"#)

    public static func autolink(_ line: String) -> (indent: String, url: String)? {
        let ns = line as NSString
        guard let m = autolinkRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)))
    }
}

/// The Format menu's commands, sent down the key window's responder chain to the
/// note being edited (`MarkdownTextView` implements them on both platforms; the
/// phone's keyboard bar sends them straight to its view).
public enum EditorCommand: CaseIterable, Sendable {
    case bold, italic, strikethrough, highlight, code, link
    case heading1, heading2, heading3, heading4, heading5, heading6
    case bulletList, numberedList, task, toggleTaskDone, quote, codeBlock, horizontalRule
    case foldSection, unfoldSection, foldAll, unfoldAll
    case markUpPicture, attachFile
    case insertTable, tableRowAbove, tableRowBelow, tableColumnLeft, tableColumnRight, tableDeleteRow, tableDeleteColumn
    case tableAlignLeft, tableAlignCenter, tableAlignRight, tableDelete

    var selector: Selector {
        switch self {
        case .bold: return #selector(MarkdownTextView.toggleBold(_:))
        case .italic: return #selector(MarkdownTextView.toggleItalic(_:))
        case .strikethrough: return #selector(MarkdownTextView.toggleStrikethrough(_:))
        case .highlight: return #selector(MarkdownTextView.toggleHighlight(_:))
        case .code: return #selector(MarkdownTextView.toggleInlineCode(_:))
        case .link: return #selector(MarkdownTextView.insertLink(_:))
        case .heading1: return #selector(MarkdownTextView.heading1(_:))
        case .heading2: return #selector(MarkdownTextView.heading2(_:))
        case .heading3: return #selector(MarkdownTextView.heading3(_:))
        case .heading4: return #selector(MarkdownTextView.heading4(_:))
        case .heading5: return #selector(MarkdownTextView.heading5(_:))
        case .heading6: return #selector(MarkdownTextView.heading6(_:))
        case .bulletList: return #selector(MarkdownTextView.toggleBulletList(_:))
        case .numberedList: return #selector(MarkdownTextView.toggleNumberedList(_:))
        case .task: return #selector(MarkdownTextView.toggleTask(_:))
        case .toggleTaskDone: return #selector(MarkdownTextView.toggleTaskDone(_:))
        case .quote: return #selector(MarkdownTextView.toggleQuote(_:))
        case .codeBlock: return #selector(MarkdownTextView.toggleCodeBlock(_:))
        case .horizontalRule: return #selector(MarkdownTextView.insertHorizontalRule(_:))
        case .foldSection: return #selector(MarkdownTextView.foldSection(_:))
        case .unfoldSection: return #selector(MarkdownTextView.unfoldSection(_:))
        case .foldAll: return #selector(MarkdownTextView.foldAllSections(_:))
        case .unfoldAll: return #selector(MarkdownTextView.unfoldAllSections(_:))
        case .markUpPicture: return #selector(MarkdownTextView.markUpPicture(_:))
        case .attachFile: return #selector(MarkdownTextView.attachFile(_:))
        case .insertTable: return #selector(MarkdownTextView.insertTable(_:))
        case .tableRowAbove: return #selector(MarkdownTextView.addTableRowAbove(_:))
        case .tableRowBelow: return #selector(MarkdownTextView.addTableRowBelow(_:))
        case .tableColumnLeft: return #selector(MarkdownTextView.addTableColumnLeft(_:))
        case .tableColumnRight: return #selector(MarkdownTextView.addTableColumnRight(_:))
        case .tableDeleteRow: return #selector(MarkdownTextView.deleteTableRow(_:))
        case .tableDeleteColumn: return #selector(MarkdownTextView.deleteTableColumn(_:))
        case .tableAlignLeft: return #selector(MarkdownTextView.alignTableColumnLeft(_:))
        case .tableAlignCenter: return #selector(MarkdownTextView.alignTableColumnCenter(_:))
        case .tableAlignRight: return #selector(MarkdownTextView.alignTableColumnRight(_:))
        case .tableDelete: return #selector(MarkdownTextView.deleteTable(_:))
        }
    }

    /// Menu title.
    public var title: String {
        switch self {
        case .bold: return "Bold"
        case .italic: return "Italic"
        case .strikethrough: return "Strikethrough"
        case .highlight: return "Highlight"
        case .code: return "Inline Code"
        case .link: return "Link"
        case .heading1: return "Heading 1"
        case .heading2: return "Heading 2"
        case .heading3: return "Heading 3"
        case .heading4: return "Heading 4"
        case .heading5: return "Heading 5"
        case .heading6: return "Heading 6"
        case .bulletList: return "Bulleted List"
        case .numberedList: return "Numbered List"
        case .task: return "Task"
        case .toggleTaskDone: return "Mark Task Done"
        case .quote: return "Block Quote"
        case .codeBlock: return "Code Block"
        case .horizontalRule: return "Horizontal Rule"
        case .foldSection: return "Fold Section"
        case .unfoldSection: return "Unfold Section"
        case .foldAll: return "Fold All Sections"
        case .unfoldAll: return "Unfold All Sections"
        case .markUpPicture: return "Mark Up Picture"
        case .attachFile: return "Attach File…"
        case .insertTable: return "Insert Table"
        case .tableRowAbove: return "Add Row Above"
        case .tableRowBelow: return "Add Row Below"
        case .tableColumnLeft: return "Add Column Left"
        case .tableColumnRight: return "Add Column Right"
        case .tableDeleteRow: return "Delete Row"
        case .tableDeleteColumn: return "Delete Column"
        case .tableAlignLeft: return "Align Column Left"
        case .tableAlignCenter: return "Align Column Centre"
        case .tableAlignRight: return "Align Column Right"
        case .tableDelete: return "Delete Table"
        }
    }

    #if canImport(AppKit)
    /// Send the command to the note being edited; beeps when no note has the focus.
    @MainActor public func perform() {
        if !NSApp.sendAction(selector, to: nil, from: nil) { NSSound.beep() }
    }

    /// Send the command to the note with the focus in `window`, whether or not the app is
    /// in front (the `--type` flag's `{markup}`). False when nothing there takes it.
    @MainActor @discardableResult public func perform(in window: NSWindow) -> Bool {
        window.firstResponder?.tryToPerform(selector, with: nil) ?? false
    }
    #endif
}

// MARK: - The editing itself, over either toolkit's text view

/// What Return, Tab and the Format commands need from a text view, so the editing
/// is written once: the storage and the selection, one undoable replacement through
/// the view's own change hooks, an undo group, and the clipboard.
@MainActor
protocol MarkdownEditing: AnyObject {
    var styler: MarkdownStyler { get }
    var markdownStorage: NSTextStorage? { get }
    /// The selection as a character range (a caret when its length is 0).
    var markdownSelection: NSRange { get set }
    /// One undoable replacement; false when the view refused it.
    @discardableResult
    func replace(_ range: NSRange, with text: String) -> Bool
    /// The selection the toolkit would make for a double-click at `location`.
    func proposedWordRange(at location: Int) -> NSRange?
    /// Several replacements that undo as one.
    func beginUndoGroup()
    func endUndoGroup()
    func clipboardString() -> String?
}

extension MarkdownEditing {
    var markdownText: NSString { (markdownStorage?.string ?? "") as NSString }

    private func grouped(_ edits: () -> Void) {
        beginUndoGroup()
        edits()
        endUndoGroup()
    }

    /// The lines the selection touches (a caret's own line when nothing is selected).
    private var selectedLines: [ScannedLine] {
        let r = markdownSelection
        let map = styler.blockMap
        guard let first = map.line(at: r.location), let last = map.line(at: r.location + r.length) else { return [] }
        // A selection ending at the very start of a line does not take that line in.
        let end = r.length > 0 && last.range.location == r.location + r.length && last.index > first.index ? last.index - 1 : last.index
        return Array(map.lines[first.index...end])
    }

    /// A line the line commands leave alone: code, and a table's lines (a row made a heading or
    /// a list item would be no row).
    private func isCodeLine(_ line: ScannedLine) -> Bool {
        if styler.gridTable(atLine: line.index) != nil { return true }
        switch line.kind { case .fenceOpen, .fenceInside, .fenceClose: return true; default: return false }
    }

    // MARK: Return

    /// Return inside a list item, task or quote starts the next one with the same
    /// marker (numbers count on); on an empty item it ends the list instead, or
    /// steps a nested item out a level. False when a plain newline is wanted.
    func returnPressed() -> Bool {
        // In a table: the cell below, or a new row (`tableReturn`); after a header just typed,
        // the table itself.
        if tableReturn() || tableFromTypedHeader() { return true }
        let caret = markdownSelection
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location) else { return false }
        // Return at the end of a folded heading opens an empty line under it on the page, which
        // in the file is after the section's text: a fold leaves the blank lines that close a
        // section in view (`foldEnd`), so the line shows, takes a `## ` heading of its own (a bare
        // `##` already ends the section, `MarkdownStyler.bareHeadingLevel`) or stays a gap. Text
        // typed there is the section's and opens the fold. Until 0.26.1 the new line was hidden.
        // (At the heading's start Return is a plain newline: a line above it.)
        if case .heading = line.kind, styler.isFolded(heading: line.index), caret.location > line.range.location {
            let lastHidden = styler.blockMap.lines[styler.foldEnd(afterHeading: line.index) - 1]
            let target = lastHidden.range.location + lastHidden.range.length
            guard replace(NSRange(location: target, length: 0), with: "\n") else { return true }
            markdownSelection = NSRange(location: target + 1, length: 0)
            return true
        }
        if case .rule = line.kind { return false }
        // Return on a block's closing fence leaves the block wherever on the fence the caret
        // is: at its start a plain newline pushed the fence down a line and stayed inside.
        if line.kind == .fenceClose {
            let end = line.range.location + line.range.length
            guard replace(NSRange(location: end, length: 0), with: "\n") else { return false }
            markdownSelection = NSRange(location: end + 1, length: 0)
            return true
        }
        // Return at the end of a fence just typed closes the block: a blank line to type into
        // and the closing fence under it, so the rest of the note is not swept into the block
        // (the fence lines after this one pair off among themselves when they are even in
        // number; an odd count means one of them is this block's own close already).
        if case .fenceOpen = line.kind, caret.location == line.range.location + line.range.length,
           fenceLinesAfter(line.index) % 2 == 0, let marks = fenceMarks(line.text) {
            let atEnd = caret.location >= markdownText.length
            guard replace(caret, with: "\n\n" + marks + (atEnd ? "\n" : "")) else { return false }
            markdownSelection = NSRange(location: caret.location + 1, length: 0)
            return true
        }
        guard !isCodeLine(line), let prefix = LinePrefix.parse(line.text),
              caret.location >= line.range.location + prefix.length else { return false }
        if prefix.length >= line.range.length {
            // An empty item: step out a level, or end the list.
            if prefix.indent.isEmpty {
                replace(line.range, with: "")
                markdownSelection = NSRange(location: line.range.location, length: 0)
            } else {
                let indentLength = (prefix.indent as NSString).length
                let outdented = LinePrefix.outdented(prefix.indent)
                grouped {
                    replace(NSRange(location: line.range.location, length: indentLength), with: outdented)
                    markdownSelection = NSRange(location: line.range.location + line.range.length - indentLength + (outdented as NSString).length, length: 0)
                    renumberList(around: line.index)
                }
            }
            return true
        }
        let insert = "\n" + LinePrefix.continuation(of: prefix)
        // Splitting an item before a space: the space goes, so the new item does not start with one.
        var replaced = caret
        if caret.location < line.range.location + line.range.length, markdownText.character(at: caret.location) == 0x20 { replaced.length = 1 }
        grouped {
            replace(replaced, with: insert)
            markdownSelection = NSRange(location: caret.location + (insert as NSString).length, length: 0)
            renumberList(around: line.index + 1)
        }
        return true
    }

    /// The run of backticks or tildes a fence line opens with, or nil.
    private func fenceMarks(_ text: String) -> String? {
        let marks = text.drop { $0 == " " || $0 == "\t" }
        guard let mark = marks.first, mark == "`" || mark == "~" else { return nil }
        return String(marks.prefix { $0 == mark })
    }

    /// How many lines after `index` open with a fence, whatever the block map makes of them.
    private func fenceLinesAfter(_ index: Int) -> Int {
        styler.blockMap.lines.dropFirst(index + 1).filter { (fenceMarks($0.text)?.count ?? 0) >= 3 }.count
    }

    // MARK: Backspace on a marker

    /// ⌫ just after a line's marker — a bullet, number, task mark, quote mark or a heading's
    /// hashes — takes the marker off (a nested item steps out a level first) instead of eating
    /// the space after it and leaving a bare `-` in the text: the line goes back to plain text,
    /// as it does in Bear and Notes. False when the caret is anywhere else.
    func backspaceOnMarker() -> Bool {
        let caret = markdownSelection
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location), !isCodeLine(line) else { return false }
        let heading = LinePrefix.headingMarkerLength(line.text)
        if heading > 0 {
            guard caret.location == line.range.location + heading else { return false }
            guard replace(NSRange(location: line.range.location, length: heading), with: "") else { return false }
            markdownSelection = NSRange(location: line.range.location, length: 0)
            return true
        }
        guard let prefix = LinePrefix.parse(line.text), caret.location == line.range.location + prefix.length else { return false }
        let indentLength = (prefix.indent as NSString).length
        if case .quote = prefix.kind {
        } else if !prefix.indent.isEmpty {
            let outdented = LinePrefix.outdented(prefix.indent)
            grouped {
                replace(NSRange(location: line.range.location, length: indentLength), with: outdented)
                markdownSelection = NSRange(location: caret.location - indentLength + (outdented as NSString).length, length: 0)
                renumberList(around: line.index)
            }
            return true
        }
        grouped {
            replace(NSRange(location: line.range.location, length: prefix.length), with: "")
            markdownSelection = NSRange(location: line.range.location, length: 0)
            if line.index + 1 < styler.blockMap.lines.count { renumberList(around: line.index + 1) }
        }
        return true
    }

    // MARK: The caret on a picture or card

    /// The picture or link-card line the caret rests on. A collapsed line holds the caret only at
    /// its end, where the block as a whole is selected (outlined): typing there goes to a new line
    /// under it (`typedOnBlock`), Return opens one, ⌫ and ⌦ remove the block
    /// (`deleteCollapsedNeighbour`), and ← steps back over it to the line above.
    var blockUnderCaret: ScannedLine? {
        let caret = markdownSelection
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location), styler.isCollapsed(line: line.index),
              caret.location == line.range.location + line.range.length else { return nil }
        return line
    }

    /// Where a caret asked for at `caret` may rest: never inside a folded section, which is
    /// stepped over whole in the direction of travel (from `lastCaret`), and on a picture or
    /// card line only at its end. Coming onto such a line from either side lands there, so
    /// ↓ and ↑ stop on every block and a click in the picture selects it; ← from the block's
    /// end goes to the end of the line above it.
    func restingCaret(_ caret: Int, lastCaret: Int) -> Int {
        let lines = styler.blockMap.lines
        guard let line = styler.blockMap.line(at: caret) else { return caret }
        let forward = caret >= lastCaret
        if styler.isHidden(line: line.index) {
            var first = line.index, last = line.index
            while first > 0, styler.isHidden(line: first - 1) { first -= 1 }
            while last + 1 < lines.count, styler.isHidden(line: last + 1) { last += 1 }
            let runEnd = lines[last].range.location + lines[last].range.length
            if forward, last + 1 < lines.count { return restingCaret(runEnd + 1, lastCaret: runEnd) }
            if forward { return min(markdownText.length, runEnd + 1) }
            if first > 0 { return lines[first].range.location - 1 }
            return min(markdownText.length, runEnd + 1)
        }
        // On a table's line: only inside a cell.
        if let table = styler.gridTable(atLine: line.index) { return tableRestingCaret(caret, lastCaret: lastCaret, table: table) }
        let end = line.range.location + line.range.length
        guard styler.isCollapsed(line: line.index), caret != end else { return caret }
        // Onto the block from above or below: its end. From its end, stepping back: the line above.
        if lastCaret > end || lastCaret < line.range.location || lastCaret == caret { return end }
        guard line.index > 0 else { return end }
        let above = lines[line.index - 1]
        return restingCaret(above.range.location + above.range.length, lastCaret: caret)
    }

    /// Text typed with a block selected goes on a new line under it (its own line's markdown
    /// is never written into). False when the caret is not on a block.
    @discardableResult
    func typedOnBlock(_ text: String) -> Bool {
        guard text != "\n", blockUnderCaret != nil else { return false }
        let caret = markdownSelection
        let insert = "\n" + text
        guard replace(caret, with: insert) else { return false }
        markdownSelection = NSRange(location: caret.location + (insert as NSString).length, length: 0)
        return true
    }

    // MARK: Leaving a code block

    /// The run of backticks or tildes on the fence that opens the block code line `index` is in.
    private func openingFence(ofBlockAt index: Int) -> String? {
        let lines = styler.blockMap.lines
        var i = index - 1
        while i >= 0 {
            if case .fenceOpen = lines[i].kind {
                let marks = lines[i].text.drop { $0 == " " || $0 == "\t" }
                guard let mark = marks.first else { return nil }
                return String(marks.prefix { $0 == mark })
            }
            guard lines[i].kind == .fenceInside else { return nil }
            i -= 1
        }
        return nil
    }

    /// The backtick (or tilde) that completes a block's closing fence also leaves the block:
    /// the caret goes to the line under the fence, a new one unless a blank line is there
    /// already. Typed on the line just above a closing fence the block already has (the Format
    /// command writes both fences, and the lower one is hidden until the caret is on it), the
    /// typed fence is taken back rather than left to close the block early and turn the old
    /// fence into the opening of a second block running to the end of the note. One undoable
    /// edit; false when the mark is just a character.
    func fenceMarkTyped(_ mark: String) -> Bool {
        let caret = markdownSelection
        guard mark == "`" || mark == "~", caret.length == 0,
              let line = styler.blockMap.line(at: caret.location), line.kind == .fenceInside,
              caret.location == line.range.location + line.range.length,
              let fence = openingFence(ofBlockAt: line.index) else { return false }
        let typed = line.text + mark
        let marks = typed.drop { $0 == " " }
        guard typed.count - marks.count <= 3, marks == Substring(fence) else { return false }
        let lines = styler.blockMap.lines
        grouped {
            if line.index + 1 < lines.count, lines[line.index + 1].kind == .fenceClose {
                let close = lines[line.index + 1]
                let typedOver = NSRange(location: line.range.location - 1, length: line.range.length + 1)
                guard replace(typedOver, with: "") else { return }
                landBelowFence(endingAt: close.range.location + close.range.length - typedOver.length)
            } else if replace(caret, with: mark) {
                landBelowFence(endingAt: caret.location + 1)
            }
        }
        return true
    }

    /// The dash that completes a `---` line draws the rule and puts the caret on a new line
    /// under it: the dashes hide as soon as the rule is complete, so a caret left at the
    /// line's end sat at its start, in front of the rule. Dashes only: `***` and `___` may be
    /// the start of bold italics.
    func ruleMarkTyped(_ mark: String) -> Bool {
        let caret = markdownSelection
        guard mark == "-", caret.length == 0,
              let line = styler.blockMap.line(at: caret.location), line.kind != .rule, !isCodeLine(line),
              caret.location == line.range.location + line.range.length else { return false }
        let typed = line.text + mark
        guard typed.allSatisfy({ $0 == "-" || $0 == " " }), BlockMap.scan(typed).lines.first?.kind == .rule,
              replace(caret, with: mark + "\n") else { return false }
        markdownSelection = NSRange(location: caret.location + 2, length: 0)
        return true
    }

    /// Put the caret on the line under the closing fence that ends at `end`: the blank line
    /// there, else a new one.
    private func landBelowFence(endingAt end: Int) {
        let lines = styler.blockMap.lines
        if let fence = styler.blockMap.line(at: end), fence.index + 1 < lines.count, lines[fence.index + 1].kind == .blank {
            markdownSelection = NSRange(location: lines[fence.index + 1].range.location, length: 0)
            return
        }
        guard replace(NSRange(location: end, length: 0), with: "\n") else { return }
        markdownSelection = NSRange(location: end + 1, length: 0)
    }

    /// ↓ (or → at the very end) on a closing fence that is the note's last line: there is no
    /// line to step onto, so one is made. On the last line of a block left open at the end of
    /// the note (no closing fence was ever typed, so the block runs to the end and there was no
    /// way out of it), the block is closed first: its closing fence goes under the line (or onto
    /// it, when the line is empty) and the caret onto a new line below. False anywhere else.
    func stepOutBelowLastBlock() -> Bool {
        let caret = markdownSelection
        let length = markdownText.length
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location),
              line.range.location + line.range.length == length else { return false }
        if line.kind == .fenceClose {
            landBelowFence(endingAt: length)
            return true
        }
        let marks: String?
        if case .fenceOpen = line.kind {
            marks = fenceMarks(line.text)
        } else if line.kind == .fenceInside {
            marks = openingFence(ofBlockAt: line.index)
        } else {
            marks = nil
        }
        guard let marks else { return false }
        let close = (line.range.length == 0 && line.kind == .fenceInside ? "" : "\n") + marks + "\n"
        guard replace(NSRange(location: length, length: 0), with: close) else { return false }
        markdownSelection = NSRange(location: length + (close as NSString).length, length: 0)
        return true
    }

    // MARK: Numbering

    /// Put the numbers of the list around line `index` in order: each level counts on from
    /// its first item (the outermost keeps the number it starts with, so a list continuing
    /// after a paragraph is left alone) and a nested list starts again at 1 under each item
    /// above it. The list is the run of list, task and indented lines around `index`; a blank
    /// or other line ends it either way. Lines already right are not touched.
    func renumberList(around index: Int) {
        let lines = styler.blockMap.lines
        guard index >= 0, index < lines.count else { return }
        func inList(_ line: ScannedLine) -> Bool {
            switch line.kind {
            case .listItem, .task: return true
            case .plain: return line.text.first.map { $0 == " " || $0 == "\t" } ?? false
            default: return false
            }
        }
        guard inList(lines[index]) else { return }
        var first = index, last = index
        while first > 0, inList(lines[first - 1]) { first -= 1 }
        while last + 1 < lines.count, inList(lines[last + 1]) { last += 1 }
        // One counter per open level, by indent width in columns.
        var counters: [(columns: Int, number: Int)] = []
        var wanted: [Int: String] = [:]
        for line in lines[first...last] {
            guard let prefix = LinePrefix.parse(line.text) else { continue }
            if case .quote = prefix.kind { continue }
            let columns = prefix.indent.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
            while let open = counters.last, open.columns > columns { counters.removeLast() }
            guard case .numbered(let number, _) = prefix.kind else { continue }
            if let open = counters.last, open.columns == columns {
                counters[counters.count - 1].number += 1
            } else {
                counters.append((columns, counters.isEmpty ? number : 1))
            }
            let right = counters[counters.count - 1].number
            guard right != number else { continue }
            let indentLength = (prefix.indent as NSString).length
            let ns = line.text as NSString
            var digits = 0
            while indentLength + digits < ns.length, (0x30...0x39).contains(ns.character(at: indentLength + digits)) { digits += 1 }
            wanted[line.index] = prefix.indent + String(right) + ns.substring(from: indentLength + digits)
        }
        guard !wanted.isEmpty else { return }
        rewriteLines(lines[first...last].filter { wanted[$0.index] != nil }) { wanted[$0.index] ?? $0.text }
    }

    // MARK: Space

    /// A space typed after `[]` or `[ ]` at the start of a line (after a bullet or not) makes the
    /// line a task, `- [ ] `, in one undoable edit (⌘Z gives back the brackets as typed).
    /// False when a plain space is wanted.
    func spacePressed() -> Bool {
        let caret = markdownSelection
        guard caret.length == 0, let line = styler.blockMap.line(at: caret.location), !isCodeLine(line) else { return false }
        let typed = NSRange(location: line.range.location, length: caret.location - line.range.location)
        let before = markdownText.substring(with: typed)
        guard let prefix = LinePrefix.taskShorthand(before), prefix != before + " " else { return false }
        grouped { replace(typed, with: prefix) }
        markdownSelection = NSRange(location: line.range.location + (prefix as NSString).length, length: 0)
        return true
    }

    // MARK: Tab

    /// Indent (+1) or outdent (-1) every list or task line the selection touches.
    /// False when none of them is one.
    @discardableResult
    func indentListLines(by delta: Int) -> Bool {
        let lines = selectedLines.filter { line in
            if case .rule = line.kind { return false }
            guard !isCodeLine(line), let p = LinePrefix.parse(line.text) else { return false }
            if case .quote = p.kind { return false }
            return true
        }
        guard !lines.isEmpty else { return false }
        let selection = markdownSelection
        var caret = selection.location
        var coveredStart = lines[0].range.location, coveredEnd = lines[lines.count - 1].range.location + lines[lines.count - 1].range.length
        grouped {
            for line in lines.reversed() {
                guard let p = LinePrefix.parse(line.text) else { continue }
                let indentRange = NSRange(location: line.range.location, length: (p.indent as NSString).length)
                let newIndent = delta > 0 ? p.indent + LinePrefix.indentUnit : LinePrefix.outdented(p.indent)
                let change = (newIndent as NSString).length - indentRange.length
                guard change != 0, replace(indentRange, with: newIndent) else { continue }
                coveredEnd += change
                if caret >= line.range.location { caret = max(line.range.location, caret + change) }
            }
            if selection.length == 0 {
                markdownSelection = NSRange(location: caret, length: 0)
            } else {
                markdownSelection = NSRange(location: coveredStart, length: coveredEnd - coveredStart)
            }
            // A numbered item moved to another level takes that level's next number (1 under a new parent).
            renumberList(around: lines[0].index)
        }
        return true
    }

    // MARK: Inline styles

    /// The word under a caret, or an empty range at the caret when it is not on one.
    func wordRange(at location: Int) -> NSRange {
        let ns = markdownText
        guard ns.length > 0, let proposed = proposedWordRange(at: location),
              proposed.length > 0, proposed.location + proposed.length <= ns.length else { return NSRange(location: location, length: 0) }
        let word = ns.substring(with: proposed)
        let letters = word.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        guard letters, word.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return NSRange(location: location, length: 0) }
        return proposed
    }

    /// Wrap the selection (or the word at the caret) in `marker`, or unwrap it
    /// when the markers are already there.
    func toggleInline(_ marker: String) {
        let ns = markdownText
        var range = markdownSelection
        if range.length == 0 { range = wordRange(at: range.location) }
        let m = (marker as NSString).length
        // Markers just outside the selection.
        if range.location >= m, range.location + range.length + m <= ns.length,
           ns.substring(with: NSRange(location: range.location - m, length: m)) == marker,
           ns.substring(with: NSRange(location: range.location + range.length, length: m)) == marker {
            let inner = ns.substring(with: range)
            replace(NSRange(location: range.location - m, length: range.length + 2 * m), with: inner)
            markdownSelection = NSRange(location: range.location - m, length: range.length)
            return
        }
        // Markers inside the selection.
        let text = ns.substring(with: range)
        if range.length >= 2 * m, text.hasPrefix(marker), text.hasSuffix(marker) {
            let inner = (text as NSString).substring(with: NSRange(location: m, length: range.length - 2 * m))
            replace(range, with: inner)
            markdownSelection = NSRange(location: range.location, length: range.length - 2 * m)
            return
        }
        replace(range, with: marker + text + marker)
        markdownSelection = NSRange(location: range.location + m, length: range.length)
    }

    /// `[text](url)`: the selection (or word) becomes the text, a URL on the
    /// clipboard the address; otherwise the caret lands where the address goes.
    func insertLinkMarkdown() {
        let ns = markdownText
        var range = markdownSelection
        if range.length == 0 { range = wordRange(at: range.location) }
        let text = ns.substring(with: range)
        let clipboard = clipboardString()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clipboardURL = isWebAddress(clipboard) ? clipboard : nil
        if isWebAddress(text) {
            // The selection is the address: name it.
            replace(range, with: "[](\(text))")
            markdownSelection = NSRange(location: range.location + 1, length: 0)
            return
        }
        let url = clipboardURL ?? ""
        replace(range, with: "[\(text)](\(url))")
        if clipboardURL != nil {
            markdownSelection = NSRange(location: range.location + 1 + range.length + 2 + (url as NSString).length + 1, length: 0)
        } else {
            markdownSelection = NSRange(location: range.location + 1 + range.length + 2, length: 0)
        }
    }

    // MARK: Headings

    /// Make the selected lines headings of `level`; lines already at that level go back to plain text.
    func setHeading(level: Int) {
        let lines = selectedLines.filter { !isCodeLine($0) }
        guard !lines.isEmpty else { return }
        let marker = String(repeating: "#", count: level) + " "
        let allAtLevel = lines.allSatisfy { if case .heading(let l) = $0.kind { return l == level }; return false }
        rewriteLines(lines) { line in
            let stripped = strippingBlockPrefix(line.text)
            return allAtLevel ? stripped : marker + stripped
        }
    }

    /// Replace each line's text, then select the rewritten lines (or keep a lone caret on its line).
    private func rewriteLines(_ lines: [ScannedLine], _ transform: (ScannedLine) -> String) {
        let selection = markdownSelection
        var caret = selection.location
        var start = lines[0].range.location
        var end = lines[lines.count - 1].range.location + lines[lines.count - 1].range.length
        grouped {
            for line in lines.reversed() {
                let text = transform(line)
                guard text != line.text, replace(line.range, with: text) else { continue }
                let change = (text as NSString).length - line.range.length
                end += change
                if caret > line.range.location + line.range.length { caret += change }
                else if caret > line.range.location { caret = min(max(line.range.location, caret + change), line.range.location + (text as NSString).length) }
                else if caret == line.range.location, lines.count == 1 { caret = line.range.location + (text as NSString).length - (strippingBlockPrefix(text) as NSString).length }
            }
        }
        start = min(start, end)
        if selection.length == 0 {
            markdownSelection = NSRange(location: min(caret, markdownText.length), length: 0)
        } else {
            markdownSelection = NSRange(location: start, length: end - start)
        }
    }

    // MARK: Lists, tasks and quotes

    /// Give the selected lines this prefix; when every one already has it, take it off.
    /// Blank lines inside a multi-line selection are left alone.
    func setPrefix(_ kind: LinePrefix.Kind) {
        var lines = selectedLines.filter { !isCodeLine($0) }
        if lines.count > 1 { lines = lines.filter { if case .blank = $0.kind { return false }; return true } }
        guard !lines.isEmpty else { return }
        let allHave = lines.allSatisfy { line in
            guard let p = LinePrefix.parse(line.text) else { return false }
            return sameKind(p.kind, kind)
        }
        // Lines are rewritten bottom-up, so numbers come from position, not visit order.
        let position = Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($1.index, $0 + 1) })
        rewriteLines(lines) { line in
            let existing = LinePrefix.parse(line.text)
            let rest = strippingBlockPrefix(line.text)
            if allHave { return (existing?.indent ?? "") + rest }
            let indent: String = { if case .quote = kind { return "" }; return existing?.indent ?? "" }()
            var marker = kind
            switch kind {
            case .numbered(_, let d): marker = .numbered(position[line.index] ?? 1, d)
            case .bullet, .task:
                // Keep the bullet character a line already used.
                if let existing, case .bullet(let b) = existing.kind, case .task(_, let s) = kind { marker = .task(bullet: b, status: s) }
                if let existing, case .task(let b, _) = existing.kind, case .bullet = kind { marker = .bullet(b) }
            default: break
            }
            return indent + LinePrefix.marker(marker) + rest
        }
    }

    /// Tick the selected tasks (done ↔ not started); a line that is not a task becomes one.
    func toggleTaskDoneLines() {
        let lines = selectedLines.filter { !isCodeLine($0) }
        guard !lines.isEmpty else { return }
        let tasks = lines.filter { if case .task = $0.kind { return true }; return false }
        if tasks.isEmpty { setPrefix(.task(bullet: "-", status: .notStarted)); return }
        rewriteLines(tasks) { line in
            guard let parsed = TaskLineParser.parse(line.text),
                  let replaced = TaskLineParser.replacingStatus(in: line.text, with: parsed.status.toggled) else { return line.text }
            return replaced
        }
    }

    // MARK: Link cards

    /// Write a card's line as `<url>`: a link in the text, with no card standing in for it.
    func showLinkAsText(line index: Int) {
        let lines = styler.blockMap.lines
        guard index < lines.count, case .urlLine(let url) = lines[index].kind else { return }
        let indent = String(lines[index].text.prefix { $0 == " " || $0 == "\t" })
        replace(lines[index].range, with: indent + "<" + url + ">")
    }

    /// The reverse: a `<url>` line becomes the bare address, which a card stands in for.
    func showLinkAsCard(line index: Int) {
        let lines = styler.blockMap.lines
        guard index < lines.count, let link = LinkLine.autolink(lines[index].text) else { return }
        replace(lines[index].range, with: link.indent + link.url)
    }

    // MARK: Blocks

    /// Fence the selected lines as a code block; inside a fenced block, the fences go.
    func toggleCodeBlockLines() {
        let lines = selectedLines
        guard let first = lines.first, let last = lines.last else { return }
        let map = styler.blockMap
        // Inside a block already: remove its fences.
        if isCodeLine(first) {
            var open = first.index, close = first.index
            while open > 0, !isFenceOpen(map.lines[open]) { open -= 1 }
            while close < map.lines.count - 1, map.lines[close].kind != .fenceClose { close += 1 }
            guard isFenceOpen(map.lines[open]), map.lines[close].kind == .fenceClose else { return }
            let openRange = NSRange(location: map.lines[open].range.location, length: map.lines[open].range.length + 1)
            let closeLine = map.lines[close]
            let closeRange = NSRange(location: max(0, closeLine.range.location - 1), length: min(markdownText.length - max(0, closeLine.range.location - 1), closeLine.range.length + 1))
            grouped {
                replace(closeRange, with: "")
                replace(openRange, with: "")
            }
            markdownSelection = NSRange(location: openRange.location, length: 0)
            return
        }
        let ns = markdownText
        let start = first.range.location
        let end = last.range.location + last.range.length
        let body = ns.substring(with: NSRange(location: start, length: end - start))
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Nothing selected: an empty block, caret inside it.
            let before = start > 0 && ns.substring(with: NSRange(location: start - 1, length: 1)) != "\n" ? "\n" : ""
            let insert = before + "```\n\n```"
            // A block that ends the note gets a line after it, or there is nowhere to step out to.
            let after = end >= ns.length ? "\n" : ""
            replace(NSRange(location: start, length: end - start), with: insert + after)
            markdownSelection = NSRange(location: start + (before as NSString).length + 4, length: 0)
            return
        }
        replace(NSRange(location: start, length: end - start), with: "```\n" + body + "\n```" + (end >= ns.length ? "\n" : ""))
        markdownSelection = NSRange(location: start, length: (body as NSString).length + 8)
    }

    /// ⌫ at the start of the line under a picture or link card, or ⌦ at the end of the line
    /// above one, removes that line, markdown and newline together, instead of joining it
    /// to its neighbour: the caret cannot rest on a collapsed line, so the join only sent it
    /// up a line and left the picture standing (found 2026-10-26). Folded sections are left
    /// to the toolkit. False when the caret is not beside a collapsed line.
    @discardableResult
    func deleteCollapsedNeighbour(backward: Bool) -> Bool {
        let selection = markdownSelection
        guard selection.length == 0, let line = styler.blockMap.line(at: selection.location) else { return false }
        // The block itself is selected (the caret rests at its end): either key removes it.
        if let block = blockUnderCaret { return removeLine(block.index) }
        if backward {
            guard selection.location == line.range.location, line.index > 0,
                  styler.isCollapsed(line: line.index - 1) else { return false }
            return removeLine(line.index - 1)
        } else {
            guard selection.location == line.range.location + line.range.length,
                  line.index + 1 < styler.blockMap.lines.count, styler.isCollapsed(line: line.index + 1) else { return false }
            // The caret stays at the end of its own line: `removeLine` leaves it where the
            // removed line began, a line further down.
            guard removeLine(line.index + 1) else { return false }
            markdownSelection = selection
            return true
        }
    }

    /// Remove a whole line with its newline (the newline before it when it ends the note),
    /// undoably; the caret lands where the line began (on the next block, when another picture
    /// or card has moved up into its place).
    @discardableResult
    func removeLine(_ index: Int) -> Bool {
        let map = styler.blockMap
        guard index < map.lines.count else { return false }
        var range = map.lines[index].range
        if range.location + range.length < markdownText.length {
            range.length += 1
        } else if range.location > 0 {
            range = NSRange(location: range.location - 1, length: range.length + 1)
        }
        guard replace(range, with: "") else { return false }
        var caret = range.location
        if let next = styler.blockMap.line(at: caret), next.range.location == caret, styler.isCollapsed(line: next.index) {
            caret = next.range.location + next.range.length
        }
        markdownSelection = NSRange(location: caret, length: 0)
        return true
    }

    // MARK: Moving a picture to another line

    /// Whether a picture may be dropped into gap `gap` (before line `gap`; `lines.count` is
    /// after the last line): not above the note's opening heading (a daily note's date, which
    /// the Today panel hangs under), not inside a code block, where it would turn into code,
    /// and not among a folded section's hidden lines.
    func blockMayLand(atGap gap: Int) -> Bool {
        let lines = styler.blockMap.lines
        guard gap >= 0, gap <= lines.count else { return false }
        if gap == 0, let first = lines.first, case .heading = first.kind { return false }
        if gap > 0 {
            switch lines[gap - 1].kind { case .fenceOpen, .fenceInside: return false; default: break }
        }
        if gap < lines.count, styler.isHidden(line: gap) { return false }
        // Not between a table's rows.
        if gap > 0, gap < lines.count, let table = styler.blockMap.table(containing: gap), table.contains(gap - 1) { return false }
        return true
    }

    /// The gap after the note's empty last line is the one before it: a block always keeps a
    /// line after it, for its paragraph to reserve the picture's room in.
    func settledGap(_ gap: Int) -> Int {
        let lines = styler.blockMap.lines
        if gap == lines.count, lines.count > 1, lines[gap - 1].range.length == 0 { return gap - 1 }
        return gap
    }

    /// Move line `index` (a picture's, dragged) to sit before line `gap`, as one undo step; the
    /// caret lands at its end, so the picture stays selected. The line is taken out and written
    /// back in, two edits, so that the folded sections it passes on the way stay shut and one it
    /// lands in opens (`MarkdownStyler.openFolds`). False when it would not move.
    @discardableResult
    func moveLine(_ index: Int, toGap gap: Int) -> Bool {
        let lines = styler.blockMap.lines
        let gap = settledGap(gap)
        guard index < lines.count, gap != index, gap != index + 1, blockMayLand(atGap: gap) else { return false }
        let line = lines[index]
        let length = markdownText.length
        var removal = line.range
        if removal.location + removal.length < length {
            removal.length += 1
        } else if removal.location > 0 {
            removal = NSRange(location: removal.location - 1, length: removal.length + 1)
        }
        // Where it goes, in the text as it is once the line is out. Moved to the note's end it
        // takes a newline before it and leaves a line after it, as `insertMarkdown` does.
        var at = gap < lines.count ? lines[gap].range.location : length
        if at > removal.location { at -= removal.length }
        let insert = gap < lines.count ? line.text + "\n" : "\n" + line.text + "\n"
        var moved = false
        grouped {
            guard replace(removal, with: "") else { return }
            moved = replace(NSRange(location: at, length: 0), with: insert)
        }
        guard moved else { return false }
        let start = at + (gap < lines.count ? 0 : 1)
        markdownSelection = NSRange(location: start + line.range.length, length: 0)
        return true
    }

    /// Insert text at the selection; `ownLine` puts it on a line of its own. With a picture or
    /// card selected (the caret at its end), the text goes on a new line under it either way.
    func insertMarkdown(_ text: String, ownLine: Bool) {
        let ns = markdownText
        var range = markdownSelection
        var insert = text
        if !ownLine, blockUnderCaret != nil { insert = "\n" + insert }
        // In a table, a block (a picture, a rule) goes under the table; text goes into the cell
        // as a cell can hold it.
        if let line = styler.blockMap.line(at: range.location), let table = styler.gridTable(atLine: line.index) {
            if ownLine {
                range = NSRange(location: styler.blockMap.lines[table.last].range.upperBound, length: 0)
            } else {
                insert = MarkdownTable.escapeCell(insert)
            }
        }
        if ownLine {
            let before = range.location > 0 ? ns.substring(with: NSRange(location: range.location - 1, length: 1)) : "\n"
            let afterIndex = range.location + range.length
            let after = afterIndex < ns.length ? ns.substring(with: NSRange(location: afterIndex, length: 1)) : "\n"
            if before != "\n" { insert = "\n" + insert }
            // Always leave a line after a block so its overlay has a paragraph to reserve space in.
            if after != "\n" || afterIndex >= ns.length { insert += "\n" }
            range = NSRange(location: afterIndex, length: 0)
        }
        guard replace(range, with: insert) else { return }
        markdownSelection = NSRange(location: range.location + (insert as NSString).length, length: 0)
    }
}

/// A line without its heading marker or list/task/quote prefix (indent kept for lists).
private func strippingBlockPrefix(_ text: String) -> String {
    let ns = text as NSString
    let heading = LinePrefix.headingMarkerLength(text)
    if heading > 0 { return ns.substring(from: heading) }
    if let p = LinePrefix.parse(text) { return ns.substring(from: p.length) }
    return text
}

private func sameKind(_ a: LinePrefix.Kind, _ b: LinePrefix.Kind) -> Bool {
    switch (a, b) {
    case (.bullet, .bullet), (.numbered, .numbered), (.task, .task), (.quote, .quote): return true
    default: return false
    }
}

private func isFenceOpen(_ line: ScannedLine) -> Bool {
    if case .fenceOpen = line.kind { return true }
    return false
}

private func isWebAddress(_ s: String) -> Bool {
    guard !s.isEmpty, !s.contains(" "), let url = URL(string: s), let scheme = url.scheme else { return false }
    return ["http", "https"].contains(scheme)
}

#if canImport(AppKit)
// MARK: - The Mac view: Return, Tab and the Format menu

extension MarkdownTextView: MarkdownEditing {
    var markdownStorage: NSTextStorage? { textStorage }

    var markdownSelection: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }

    /// One undoable replacement through the text view's own change hooks.
    @discardableResult
    func replace(_ range: NSRange, with text: String) -> Bool {
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: text) else { return false }
        storage.replaceCharacters(in: range, with: text)
        didChangeText()
        return true
    }

    func proposedWordRange(at location: Int) -> NSRange? {
        selectionRange(forProposedRange: NSRange(location: location, length: 0), granularity: .selectByWord)
    }

    func beginUndoGroup() {
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
    }

    func endUndoGroup() { undoManager?.endUndoGrouping() }

    func clipboardString() -> String? { NSPasteboard.general.string(forType: .string) }

    /// ⇧↩ and ⌥↩ give a plain newline; Return continues lists, tasks and quotes.
    public override func insertNewline(_ sender: Any?) {
        defer { revealCaretAfterReturn() }
        // A cell holds no line break: there ⇧↩ and ⌥↩ are Return too.
        if selectionIsInTable { _ = tableReturn(); return }
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if !flags.contains(.shift), !flags.contains(.option), returnPressed() { return }
        super.insertNewline(sender)
    }

    /// Return on the note's last line makes a line TextKit 2 has not laid out yet, so the
    /// scroll NSTextView makes after the newline falls short of it: the new line came into
    /// view only once something was typed on it. A turn later (never inside the storage's
    /// edit processing), lay out to the end, let the view grow, and bring the caret's line
    /// into view with half a line under it.
    func revealCaretAfterReturn() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let tlm = self.textLayoutManager, let cm = tlm.textContentManager else { return }
            let caret = self.selectedRange()
            let text = self.string as NSString
            guard caret.length == 0, caret.location <= text.length,
                  text.range(of: "\n", range: NSRange(location: caret.location, length: text.length - caret.location)).location == NSNotFound,
                  let location = cm.location(tlm.documentRange.location, offsetBy: caret.location) else { return }
            tlm.ensureLayout(for: NSTextRange(location: tlm.documentRange.endLocation))
            self.updateMinSize()
            self.sizeToFit()
            var rect: CGRect?
            tlm.enumerateTextSegments(in: NSTextRange(location: location), type: .selection, options: [.rangeNotRequired]) { _, frame, _, _ in
                rect = frame
                return false
            }
            guard let r = rect else { self.scrollRangeToVisible(caret); return }
            let origin = self.textOrigin
            self.scrollToVisible(CGRect(x: r.minX + origin.x, y: r.minY + origin.y,
                                        width: 1, height: max(r.height, self.palette.pitch) + self.palette.pitch / 2))
        }
    }

    /// A typed space after `[]` at a line's start makes a task (`spacePressed`); text typed with
    /// a picture or card selected goes on a new line under it (`typedOnBlock`); a closing fence
    /// or a `---` rule just completed puts the caret under it.
    public override func insertText(_ string: Any, replacementRange: NSRange) {
        let typed = (string as? String) ?? (string as? NSAttributedString)?.string
        if !hasMarkedText(), replacementRange.location == NSNotFound || replacementRange == selectedRange(), let typed {
            if tableTyped(typed) { return }
            if typedOnBlock(typed) { return }
            if typed == " ", spacePressed() { return }
            // The mark that completes a closing fence leaves the block (`fenceMarkTyped`); the
            // dash that completes a rule goes under it (`ruleMarkTyped`).
            if fenceMarkTyped(typed) { return }
            if ruleMarkTyped(typed) { return }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// ↓, or → at the end of the text, on the closing fence of a block that ends the note
    /// makes the line under it and goes there.
    public override func moveDown(_ sender: Any?) {
        if stepOutBelowLastBlock() { return }
        if tableMoveVertically(1) { return }
        let before = selectedRange()
        super.moveDown(sender)
        if selectedRange() == before, stepIntoTable(1) { return }
        enterTable(from: before, movingDown: true)
    }

    /// ↑ and ↓ in a table go by the grid's rows, not by the hidden source's lines.
    public override func moveUp(_ sender: Any?) {
        if tableMoveVertically(-1) { return }
        let before = selectedRange()
        super.moveUp(sender)
        if selectedRange() == before, stepIntoTable(-1) { return }
        enterTable(from: before, movingDown: false)
    }

    public override func moveRight(_ sender: Any?) {
        if selectedRange().location == (string as NSString).length, stepOutBelowLastBlock() { return }
        super.moveRight(sender)
    }

    /// Tab and ⇧Tab move list items and tasks in and out a level; elsewhere they
    /// insert a tab as usual.
    public override func insertTab(_ sender: Any?) {
        if tableTab(forward: true) { return }
        if !indentListLines(by: 1) { super.insertTab(sender) }
    }

    public override func insertBacktab(_ sender: Any?) {
        if tableTab(forward: false) { return }
        if !indentListLines(by: -1) { super.insertBacktab(sender) }
    }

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
    /// ⌘↩ in a table is a new row under the caret's; elsewhere it ticks the task.
    @objc func toggleTaskDone(_ sender: Any?) { if !tableAddRow(above: false) { toggleTaskDoneLines() } }
    @objc func toggleCodeBlock(_ sender: Any?) { toggleCodeBlockLines() }
    @objc func insertHorizontalRule(_ sender: Any?) { insertMarkdown("---", ownLine: true) }
}
#endif
