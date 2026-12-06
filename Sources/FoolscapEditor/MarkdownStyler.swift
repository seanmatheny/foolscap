import FoolscapCore
import FoolscapStore
import FoolscapUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

#if canImport(AppKit)
typealias TextStorageEditActions = NSTextStorageEditActions
#else
typealias TextStorageEditActions = NSTextStorage.EditActions
#endif

/// The view whose selection decides which lines show their syntax: the Mac's
/// text view, or the phone's.
@MainActor
protocol StylerHost: AnyObject {
    var selectedCharacterRanges: [NSRange] { get }
}

/// Applies display attributes to the markdown text storage as it changes.
/// The characters are never touched: only fonts, colours and paragraph styles.
/// Attributes are applied from the storage delegate so every edit path
/// (typing, paste, task write-back, external reload) is styled the same way.
@MainActor
final class MarkdownStyler: NSObject, NSTextStorageDelegate {
    var palette: EditorPalette
    private(set) var blockMap = BlockMap(lines: [])
    private var previousFenceLines = 0
    weak var storage: NSTextStorage?
    /// Extra space below a paragraph, for overlay cards (Phase 4).
    var overlayHeights: [Int: CGFloat] = [:]
    var isRestyling = false
    /// True while a character edit is being styled from the storage's own callback. TextKit 2's
    /// content storage hears of the edit only after that callback returns, so nothing may force
    /// a layout meanwhile (`MarkdownTextView.overlaysChanged` waits for the next turn).
    private(set) var isProcessingEdit = false
    /// Called after every styling pass, outside the storage edit.
    var onStyled: (() -> Void)?
    /// The view whose selection decides which lines show their syntax.
    weak var host: StylerHost?
    private var activeLines: Set<Int> = []
    /// Bulleted lines whose `-`/`*`/`+` shows (dimmed) instead of the drawn dot: only while the
    /// selection touches the marker itself, so a bullet turns into a dot as soon as it is typed.
    private var revealedMarkers: Set<Int> = []
    /// The syntax runs the selection touches, by line, as ranges within the line's text: a
    /// heading's hashes or a quote's `>` with the caret anywhere from the line's start to just
    /// after the marker, a span's delimiters (`**`, `` ` ``, `[`…`](url)`) or a rule's dashes with
    /// the caret strictly inside them or a selection crossing them. Everything else is hidden,
    /// so `**bold**` folds up on the keystroke that completes it and a heading's `#` goes as its
    /// first letter is typed (Bear's way); the markers come back when the caret steps into them.
    private var revealedSyntax: [Int: [NSRange]] = [:]
    /// An image/URL line whose markdown was revealed from its hover badge.
    /// It collapses again as soon as the selection leaves it.
    private(set) var forcedRevealLine: Int?
    /// The lines the edits since the last `takeEditedLines` touched. The toolkit redraws only
    /// the new layout fragment, which is as wide as the text now on the line: a drawn bullet
    /// or rule standing further right (an outdented item's ring, the rule across a `---` line
    /// whose dashes just hid) would be left on screen, so the view redraws the whole band.
    private var editedLines: Set<Int> = []

    func takeEditedLines() -> Set<Int> {
        defer { editedLines = [] }
        return editedLines
    }

    // MARK: Folding

    /// Headings folded shut, by their line text (trimmed); the lines they hide
    /// are worked out again after every scan, so edits above a fold keep it.
    var foldedHeadings: Set<String> = []
    private(set) var hiddenLines: Set<Int> = []
    /// Called when the set of folded headings changes, to remember it and to lay the note out
    /// again from the given line (the first heading whose section opened or closed): TextKit 2
    /// relays only the restyled paragraphs, and with the note scrolled the viewport went on
    /// drawing the old places, the text gone and the cards piled up, until something else
    /// asked for a layout. `isProcessingEdit` says when the layout must wait a turn.
    var onFoldsChanged: ((Int) -> Void)?
    /// A hidden line takes this much height, so a folded section reads as gone
    /// while the ruling below it drifts by under a point per hundred lines.
    static let hiddenLineHeight: CGFloat = 0.01

    static func foldKey(_ line: ScannedLine) -> String { line.text.trimmingCharacters(in: .whitespaces) }

    /// One past the last line a fold of the heading at `index` hides: the next
    /// heading of the same or a higher level, or the end of the note.
    func sectionEnd(afterHeading index: Int) -> Int { Self.sectionEnd(afterHeading: index, in: blockMap) }

    static func sectionEnd(afterHeading index: Int, in map: BlockMap) -> Int {
        guard index < map.lines.count, case .heading(let level) = map.lines[index].kind else { return index + 1 }
        var i = index + 1
        while i < map.lines.count {
            if case .heading(let l) = map.lines[i].kind, l <= level { break }
            if case .plain = map.lines[i].kind, let l = bareHeadingLevel(map.lines[i].text), l <= level { break }
            i += 1
        }
        return i
    }

    /// One past the last line a fold of the heading at `index` hides: its section without the
    /// blank lines that close it, so the gaps between folded sections stay on the page and can be
    /// added to or taken away (Sean, 2026-11-24). `index + 1` when there is nothing to fold.
    func foldEnd(afterHeading index: Int) -> Int { Self.foldEnd(afterHeading: index, in: blockMap) }

    static func foldEnd(afterHeading index: Int, in map: BlockMap) -> Int {
        var end = sectionEnd(afterHeading: index, in: map)
        while end > index + 1, map.lines[end - 1].text.allSatisfy({ $0 == " " || $0 == "\t" }) { end -= 1 }
        return end
    }

    /// The level of a heading still waiting for its title (`#`, `## `), which the block map reads
    /// as plain text: it ends a section all the same, so a heading being typed after a folded
    /// section stands beside it, in view, rather than inside it.
    static func bareHeadingLevel(_ text: String) -> Int? {
        let hashes = text.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        guard text.dropFirst(hashes).allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        return hashes
    }

    func isFolded(heading index: Int) -> Bool {
        guard index < blockMap.lines.count, case .heading = blockMap.lines[index].kind else { return false }
        return foldedHeadings.contains(Self.foldKey(blockMap.lines[index])) && foldEnd(afterHeading: index) > index + 1
    }

    func isHidden(line index: Int) -> Bool { hiddenLines.contains(index) }

    /// The table whose grid stands over line `index` (`TableGridView`): its source lines are
    /// styled away and the caret keeps to their cells. Nil inside a folded section, where the
    /// table goes with the rest. This is the one test for "a table line": such lines are not in
    /// `hiddenLines` (that set means a fold) and are not collapsed blocks (`isCollapsed`), so
    /// nothing written for folds or pictures takes them for its own.
    func gridTable(atLine index: Int) -> BlockMap.TableSpan? {
        guard !hiddenLines.contains(index) else { return nil }
        return blockMap.table(containing: index)
    }

    /// True when the table has text straight above it (a heading, a line of text, a picture),
    /// with no blank line between: its header line then reserves a ruled line above the grid
    /// (`MarkdownStyler.style`, `OverlayController.repositionTables`), so the grid's top rule is
    /// not the rule that text sits on. A whole line, so the grid keeps to the page's ruling.
    /// Until 0.35.0 the grid stood right under the text, its top rule touching the descenders.
    static func tableGap(_ table: BlockMap.TableSpan, in map: BlockMap) -> Bool {
        guard table.first > 0, table.first - 1 < map.lines.count else { return false }
        return map.lines[table.first - 1].kind != .blank
    }

    /// The room a table's header line reserves above its grid: a ruled line, or none.
    func tableLeadingGap(_ table: BlockMap.TableSpan) -> CGFloat {
        Self.tableGap(table, in: blockMap) ? palette.pitch : 0
    }

    /// True while the line's syntax is showing (the selection is on it).
    func isRevealed(line index: Int) -> Bool { activeLines.contains(index) }

    /// True while a bulleted line shows its marker character rather than the dot.
    func showsBulletMarker(line index: Int) -> Bool { revealedMarkers.contains(index) }

    /// True while a `---` line shows its dashes (the caret is inside them) rather than the drawn rule.
    func showsRuleMarks(line index: Int) -> Bool { !(revealedSyntax[index] ?? []).isEmpty }

    private func recomputeHidden() {
        var hidden: Set<Int> = []
        if !foldedHeadings.isEmpty {
            for line in blockMap.lines {
                guard case .heading = line.kind, foldedHeadings.contains(Self.foldKey(line)) else { continue }
                for i in (line.index + 1)..<Self.foldEnd(afterHeading: line.index, in: blockMap) { hidden.insert(i) }
            }
        }
        hiddenLines = hidden
    }

    /// Fold or unfold one heading's section (and any other heading with the same text).
    func setFolded(_ folded: Bool, heading index: Int) {
        guard index < blockMap.lines.count, case .heading = blockMap.lines[index].kind else { return }
        let key = Self.foldKey(blockMap.lines[index])
        if folded {
            guard foldEnd(afterHeading: index) > index + 1 else { return }
            foldedHeadings.insert(key)
        } else {
            foldedHeadings.remove(key)
        }
        applyFoldChange()
    }

    func setAllFolded(_ folded: Bool) {
        if folded {
            for line in blockMap.lines {
                guard case .heading = line.kind, Self.foldEnd(afterHeading: line.index, in: blockMap) > line.index + 1 else { continue }
                foldedHeadings.insert(Self.foldKey(line))
            }
        } else {
            foldedHeadings = []
        }
        applyFoldChange()
    }

    /// Open whatever hides `line`, so it can be shown (a search result, a task's line).
    func unfold(toReveal line: Int) {
        guard hiddenLines.contains(line) else { return }
        for h in 0..<line where isFolded(heading: h) && foldEnd(afterHeading: h) > line {
            foldedHeadings.remove(Self.foldKey(blockMap.lines[h]))
        }
        applyFoldChange()
    }

    private func applyFoldChange() {
        let before = hiddenLines
        recomputeHidden()
        var changed = before.symmetricDifference(hiddenLines)
        let first = max(0, (changed.min() ?? 1) - 1)
        for line in blockMap.lines { if case .heading = line.kind { changed.insert(line.index) } }
        restyle(lines: Array(changed))
        onFoldsChanged?(first)
    }

    init(palette: EditorPalette) {
        self.palette = palette
    }

    func attach(to storage: NSTextStorage) {
        self.storage = storage
        storage.delegate = self
        restyleAll()
    }

    func restyleAll() {
        guard let storage else { return }
        blockMap = BlockMap.scan(storage.string)
        recomputeHidden()
        previousFenceLines = fenceLineCount(blockMap)
        activeLines = linesUnderSelection(blockMap)
        revealedMarkers = markersUnderSelection(blockMap)
        revealedSyntax = syntaxUnderSelection(blockMap)
        style(range: NSRange(location: 0, length: storage.length), map: blockMap)
    }

    /// A syntax run on a line: `hit` is what the selection must touch, `shown` the ranges that
    /// are then revealed (a span's two delimiters for the span's whole extent), all within the
    /// line's text. `leading` marks a line-start marker, touched by a caret at either side of it.
    private struct SyntaxRun {
        var hit: NSRange
        var shown: [NSRange]
        var leading: Bool
    }

    /// The part of a line the inline spans are read from: after the heading hashes stay in
    /// (nothing matches across them), after a quote's `>`, a task's mark or a bullet. Empty for
    /// code, rules and overlay lines, and for a task prefix with no title yet.
    private static func inlineRange(of line: ScannedLine) -> NSRange {
        let text = line.text as NSString
        let whole = NSRange(location: 0, length: text.length)
        switch line.kind {
        case .heading, .plain, .blank: return whole
        case .quote:
            let marker = match(quoteMarker, in: line.text)
            let n = marker.location == NSNotFound ? 0 : marker.length
            return NSRange(location: n, length: text.length - n)
        case .task:
            guard let parsed = TaskLineParser.parse(line.text) else { return whole }
            let start = parsed.markOffset + 2
            return NSRange(location: start, length: text.length - start)
        case .listItem:
            if let prefix = LinePrefix.parse(line.text), case .task = prefix.kind { return NSRange(location: text.length, length: 0) }
            let bullet = match(listMarker, in: line.text)
            let n = bullet.location == NSNotFound ? 0 : bullet.length
            return NSRange(location: n, length: text.length - n)
        case .fenceOpen, .fenceInside, .fenceClose, .imageLine, .fileLine, .urlLine, .rule:
            return NSRange(location: text.length, length: 0)
        }
    }

    private static func syntaxRuns(of line: ScannedLine) -> [SyntaxRun] {
        var runs: [SyntaxRun] = []
        switch line.kind {
        case .heading:
            let hashes = match(headingMarker, in: line.text)
            if hashes.location != NSNotFound { runs.append(SyntaxRun(hit: hashes, shown: [hashes], leading: true)) }
        case .quote:
            let marker = match(quoteMarker, in: line.text)
            if marker.location != NSNotFound { runs.append(SyntaxRun(hit: marker, shown: [marker], leading: true)) }
        case .rule:
            let whole = NSRange(location: 0, length: (line.text as NSString).length)
            runs.append(SyntaxRun(hit: whole, shown: [whole], leading: false))
        default: break
        }
        let inline = inlineRange(of: line)
        guard inline.length > 0 else { return runs }
        let sub = (line.text as NSString).substring(with: inline)
        for t in InlineTokenizer.tokenize(sub) where !t.syntax.isEmpty {
            let shift = { (r: NSRange) in NSRange(location: inline.location + r.location, length: r.length) }
            runs.append(SyntaxRun(hit: shift(t.range), shown: t.syntax.map(shift), leading: false))
        }
        return runs
    }

    /// The syntax the selection touches on each of its lines (see `revealedSyntax`).
    private func syntaxUnderSelection(_ map: BlockMap) -> [Int: [NSRange]] {
        guard let host else { return [:] }
        var out: [Int: [NSRange]] = [:]
        for r in host.selectedCharacterRanges {
            guard let first = map.line(at: r.location), let last = map.line(at: r.location + r.length) else { continue }
            for i in first.index...last.index {
                let line = map.lines[i]
                // A table's cells reveal their own syntax, in the grid (`cellString`).
                guard map.table(containing: i) == nil else { continue }
                let runs = Self.syntaxRuns(of: line)
                guard !runs.isEmpty else { continue }
                var shown: [NSRange] = []
                if r.length == 0 {
                    let caret = r.location - line.range.location
                    for run in runs {
                        let touched = run.leading ? caret >= run.hit.location && caret <= run.hit.location + run.hit.length
                            : caret > run.hit.location && caret < run.hit.location + run.hit.length
                        if touched { shown += run.shown }
                    }
                } else {
                    let local = NSRange(location: max(0, r.location - line.range.location),
                                        length: min(line.range.length, r.location + r.length - line.range.location) - max(0, r.location - line.range.location))
                    guard local.length > 0 else { continue }
                    for run in runs where NSIntersectionRange(local, run.hit).length > 0 { shown += run.shown }
                }
                if !shown.isEmpty { out[i, default: []] += shown }
            }
        }
        return out
    }

    /// Bulleted lines whose marker character the selection touches (a caret just before or
    /// just after the `-`).
    private func markersUnderSelection(_ map: BlockMap) -> Set<Int> {
        guard let host else { return [] }
        var out: Set<Int> = []
        for r in host.selectedCharacterRanges {
            guard let first = map.line(at: r.location), let last = map.line(at: r.location + r.length) else { continue }
            for i in first.index...last.index {
                let line = map.lines[i]
                guard case .listItem = line.kind, let prefix = LinePrefix.parse(line.text), case .bullet = prefix.kind else { continue }
                let marker = line.range.location + (prefix.indent as NSString).length
                if r.location <= marker + 1 && r.location + r.length >= marker { out.insert(i) }
            }
        }
        return out
    }

    /// Lines intersecting the current selection: their markdown syntax stays visible.
    private func linesUnderSelection(_ map: BlockMap) -> Set<Int> {
        guard let host else { return [] }
        var out: Set<Int> = []
        for r in host.selectedCharacterRanges {
            guard let first = map.line(at: r.location), let last = map.line(at: r.location + r.length) else { continue }
            for i in first.index...last.index { out.insert(i) }
        }
        return out
    }

    /// Reveal syntax on the caret's line and hide it elsewhere. Returns the lines whose look changed.
    @discardableResult
    func selectionChanged() -> Set<Int> {
        let now = linesUnderSelection(blockMap)
        let markers = markersUnderSelection(blockMap)
        let syntax = syntaxUnderSelection(blockMap)
        var changed = now.symmetricDifference(activeLines).union(markers.symmetricDifference(revealedMarkers))
        for i in Set(syntax.keys).union(revealedSyntax.keys) where syntax[i] != revealedSyntax[i] { changed.insert(i) }
        revealedMarkers = markers
        revealedSyntax = syntax
        if let forced = forcedRevealLine, !now.contains(forced) {
            forcedRevealLine = nil
            changed.insert(forced)
        }
        activeLines = now
        // A table's lines look the same wherever the caret is: its grid shows the selection.
        changed = changed.filter { blockMap.table(containing: $0) == nil }
        guard !changed.isEmpty else { return [] }
        restyle(lines: Array(changed))
        return changed
    }

    /// Show the markdown of an image/URL line (from its badge) until the caret leaves it.
    func forceReveal(line: Int) {
        let previous = forcedRevealLine
        forcedRevealLine = line
        restyle(lines: [previous, line].compactMap { $0 })
    }

    /// True for picture, file and URL lines that are drawn as a hairline (caret must skip them).
    func isCollapsed(line index: Int) -> Bool {
        guard index < blockMap.lines.count else { return false }
        switch blockMap.lines[index].kind {
        case .imageLine, .fileLine, .urlLine: return forcedRevealLine != index
        default: return false
        }
    }

    // MARK: NSTextStorageDelegate

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: TextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        MainActor.assumeIsolated {
            guard editedMask.contains(.editedCharacters), !isRestyling, let textStorage = storage else { return }
            isProcessingEdit = true
            defer { isProcessingEdit = false }
            let text = textStorage.string as NSString
            let newMap = BlockMap.scan(textStorage.string)
            let paragraphRange = text.paragraphRange(for: editedRange)
            activeLines = linesUnderSelection(newMap)
            revealedMarkers = markersUnderSelection(newMap)
            revealedSyntax = syntaxUnderSelection(newMap)
            let fenceNow = fenceLineCount(newMap)
            let touchesFence = touchesFenceLine(newMap, range: paragraphRange) || touchesFenceLine(blockMap, range: NSRange(location: paragraphRange.location, length: max(0, paragraphRange.length - delta)))
            let tableRestyle = tableChange(from: blockMap, to: newMap, edited: paragraphRange)
            let lineDelta = newMap.lines.count - blockMap.lines.count
            blockMap = newMap
            if let first = newMap.line(at: paragraphRange.location) {
                let last = newMap.line(at: max(paragraphRange.location, paragraphRange.location + paragraphRange.length - 1))?.index ?? first.index
                for i in first.index...max(first.index, last) { editedLines.insert(i) }
            }
            // Folded sections move with the text above them: their lines are re-hidden after every edit.
            // Numbered as after the edit: a Return or a joined line above a fold moves its hidden
            // lines along without changing them (their hidden attributes travel with their
            // characters), which must not count as a change and restyle the rest of the note.
            let editedLine = newMap.line(at: paragraphRange.location)?.index ?? 0
            let hiddenBefore = lineDelta == 0 ? hiddenLines
                : Set(hiddenLines.map { $0 > editedLine ? $0 + lineDelta : $0 })
            recomputeHidden()
            // Text written into a folded section opens it: Return at the end of a folded heading
            // puts the new line inside the section, and typing there went on unseen.
            let opened = openFolds(burying: editedRange, in: newMap)
            let restyle: NSRange
            if fenceNow != previousFenceLines || touchesFence || hiddenLines != hiddenBefore || opened != nil {
                let from = min(paragraphRange.location, opened ?? paragraphRange.location, tableRestyle?.location ?? paragraphRange.location)
                restyle = NSRange(location: from, length: text.length - from)
            } else if let tableRestyle {
                restyle = NSUnionRange(paragraphRange, tableRestyle)
            } else {
                restyle = paragraphRange
            }
            previousFenceLines = fenceNow
            style(range: restyle, map: newMap)
        }
    }

    /// Open every fold hiding a line the edit wrote characters into (a paste, text typed on the
    /// line under a folded section, which is the section's own, a line joined onto the section's
    /// last one by ⌫). A newline after a hidden line writes nothing into it, so Return at a folded
    /// heading's end, whose line goes after the section's text, opens nothing, and nor does ⌫ on an
    /// empty line under a folded section. Returns where the first opened heading starts, from
    /// which on the lines must be restyled, or nil when no fold was opened.
    private func openFolds(burying edited: NSRange, in map: BlockMap) -> Int? {
        guard !hiddenLines.isEmpty, let firstLine = map.line(at: edited.location) else { return nil }
        let lastLine = map.line(at: edited.location + edited.length)?.index ?? firstLine.index
        let written = (firstLine.index...max(firstLine.index, lastLine)).first { i in
            guard hiddenLines.contains(i) else { return false }
            let r = map.lines[i].range
            if edited.length > 0 { return NSIntersectionRange(r, edited).length > 0 }
            // A deletion: text now follows the join on this line.
            return edited.location >= r.location && edited.location < r.location + r.length
        }
        guard let top = written else { return nil }
        var opened: [Int] = []
        for h in 0..<top where isFolded(heading: h) && foldEnd(afterHeading: h) > top { opened.append(h) }
        guard let first = opened.first else { return nil }
        for h in opened {
            foldedHeadings.remove(Self.foldKey(map.lines[h]))
            editedLines.insert(h)
        }
        recomputeHidden()
        onFoldsChanged?(first)
        return map.lines[first].range.location
    }

    /// The lines to restyle because an edit made, ended, lengthened or shortened a table: a dash
    /// taken from the delimiter turns every row back into text, a `|` line typed under a table
    /// joins it, and none of those lines is the one edited. Nil when the tables by the edit are
    /// the same lines as before.
    private func tableChange(from old: BlockMap, to new: BlockMap, edited: NSRange) -> NSRange? {
        guard !old.tables.isEmpty || !new.tables.isEmpty, let firstLine = new.line(at: edited.location) else { return nil }
        let first = firstLine.index
        let last = new.line(at: max(edited.location, edited.location + edited.length - 1))?.index ?? first
        let shift = new.lines.count - old.lines.count
        let oldLast = last - shift
        // Where a line of the old map is now.
        func moved(_ i: Int) -> Int { i < first ? i : i > oldLast ? i + shift : min(i, last) }
        let before = old.tables.filter { $0.first <= oldLast + 1 && $0.last >= first - 1 }
            .map { BlockMap.TableSpan(first: moved($0.first), last: moved($0.last)) }
        let after = new.tables.filter { $0.first <= last + 1 && $0.last >= first - 1 }
        if before == after, let below = after.first(where: { $0.first == last + 1 }) {
            // The same table, straight under the edited lines: its header line is restyled only
            // when the line above it went from blank to text or back (`tableGap`).
            let oldSpan = BlockMap.TableSpan(first: below.first - shift, last: below.last - shift)
            guard Self.tableGap(oldSpan, in: old) != Self.tableGap(below, in: new) else { return nil }
            let header = new.lines[below.first].range
            return NSRange(location: header.location, length: min(storage?.length ?? 0, header.location + header.length + 1) - header.location)
        }
        guard before != after, let lo = (before + after).map(\.first).min(), let hi = (before + after).map(\.last).max() else { return nil }
        let from = new.lines[min(max(0, lo), new.lines.count - 1)].range.location
        let end = new.lines[min(max(0, hi), new.lines.count - 1)].range
        return NSRange(location: from, length: min((storage?.length ?? 0), end.location + end.length + 1) - from)
    }

    private func fenceLineCount(_ map: BlockMap) -> Int {
        map.lines.reduce(0) { n, l in
            switch l.kind { case .fenceOpen, .fenceClose: return n + 1; default: return n }
        }
    }

    private func touchesFenceLine(_ map: BlockMap, range: NSRange) -> Bool {
        for line in map.lines where NSIntersectionRange(line.range, range).length > 0 || line.range.location == range.location {
            switch line.kind { case .fenceOpen, .fenceClose: return true; default: break }
            if line.range.location > range.location + range.length { break }
        }
        return false
    }

    // MARK: Styling

    private func style(range: NSRange, map: BlockMap) { style(ranges: [range], map: map) }

    /// Style several ranges in one storage edit, with one `onStyled` at the end.
    private func style(ranges: [NSRange], map: BlockMap) {
        guard let storage else { return }
        let ranges = ranges.filter { $0.length > 0 || storage.length == 0 }
        guard !ranges.isEmpty else { return }
        isRestyling = true
        storage.beginEditing()
        for range in ranges {
            var language = ""
            var inBlockComment = false
            var i = firstLine(endingAtOrAfter: range.location, in: map)
            // Only code lines need the language: find the fence that opens their block.
            if i < map.lines.count, case .fenceInside = map.lines[i].kind {
                for l in map.lines[0..<i].reversed() {
                    if case .fenceOpen(let lang) = l.kind { language = lang; break }
                    if case .fenceClose = l.kind { break }
                }
            }
            while i < map.lines.count {
                let line = map.lines[i]
                i += 1
                if line.range.location >= range.location + range.length && range.length > 0 { break }
                guard NSIntersectionRange(line.range, range).length > 0 || (line.range.length == 0 && NSLocationInRange(line.range.location, range))
                        || line.range.location == range.location else { continue }
                styleLine(line, in: storage, language: &language, inBlockComment: &inBlockComment)
            }
        }
        storage.endEditing()
        isRestyling = false
        onStyled?()
    }

    /// Index of the first line whose range (newline included) reaches `offset`;
    /// no earlier line can intersect a range starting there.
    private func firstLine(endingAtOrAfter offset: Int, in map: BlockMap) -> Int {
        var lo = 0, hi = map.lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let r = map.lines[mid].range
            if r.location + r.length < offset { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Re-style specific lines (selection moves, overlay heights). Runs of
    /// adjacent lines become one range, all styled in a single pass.
    func restyle(lines indices: [Int]) {
        let map = blockMap
        let sorted = Set(indices).filter { $0 >= 0 && $0 < map.lines.count }.sorted()
        guard let first = sorted.first else { return }
        var ranges: [NSRange] = []
        var start = first, end = first
        func flush() {
            // Through the last line's newline, so an empty last line is still included.
            let a = map.lines[start].range, b = map.lines[end].range
            ranges.append(NSRange(location: a.location, length: b.location + b.length + 1 - a.location))
        }
        for i in sorted.dropFirst() {
            if i == end + 1 { end = i } else { flush(); start = i; end = i }
        }
        flush()
        style(ranges: ranges, map: map)
    }

    private static let headingMarker = try! NSRegularExpression(pattern: #"^#{1,6}\s"#)
    private static let quoteMarker = try! NSRegularExpression(pattern: #"^>\s?"#)
    private static let listMarker = try! NSRegularExpression(pattern: #"^\s*([-*+]|\d+[.)])\s"#)

    /// The extra indent a nested list or task line's paragraph starts with, so that every level
    /// of nesting steps in by `EditorPalette.listIndent` (a tab's width) however narrow the two
    /// spaces of the file's indent measure: the spaces themselves make up the rest.
    private func nestingIndent(_ lineText: String) -> CGFloat {
        guard let indent = LinePrefix.parse(lineText)?.indent, !indent.isEmpty else { return 0 }
        let level = LinePrefix.level(of: indent)
        guard level > 0 else { return 0 }
        let measured = (indent as NSString).size(withAttributes: [.font: palette.body]).width
        return max(0, CGFloat(level) * palette.listIndent - measured)
    }

    /// First match's range, or `NSNotFound` (like `range(of:options: .regularExpression)`).
    private static func match(_ regex: NSRegularExpression, in text: String) -> NSRange {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))?.range
            ?? NSRange(location: NSNotFound, length: 0)
    }

    private func styleLine(_ line: ScannedLine, in storage: NSTextStorage, language: inout String, inBlockComment: inout Bool) {
        // Include the newline so paragraph attributes cover the whole paragraph.
        let paraLength = min(storage.length - line.range.location, line.range.length + 1)
        let para = NSRange(location: line.range.location, length: max(0, paraLength))
        let p = palette
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = p.pitch
        ps.maximumLineHeight = p.pitch
        // A line inside a folded section: no ink, (almost) no height. Code fences
        // still set the language for lines that follow them.
        if hiddenLines.contains(line.index) {
            if case .fenceOpen(let lang) = line.kind { language = lang; inBlockComment = false }
            ps.minimumLineHeight = Self.hiddenLineHeight
            ps.maximumLineHeight = Self.hiddenLineHeight
            ps.paragraphSpacing = 0
            var hidden = p.hiddenAttributes
            hidden[.paragraphStyle] = ps
            hidden[.backgroundColor] = PlatformColor.clear
            hidden[.strikethroughStyle] = 0
            hidden[.underlineStyle] = 0
            storage.setAttributes(hidden, range: para)
            return
        }
        // A table's lines are all styled away: its grid (`TableGridView`) is drawn over them. Each
        // row's line is a hairline with the row's height reserved under it, as a picture's is, so
        // a row's line sits at its row's top (scrolling to the caret, a click and a find all land
        // on the right row); the delimiter line takes no room at all.
        if let table = blockMap.table(containing: line.index) {
            let delimiter = line.index == table.delimiter
            // The header line is taller by the gap above the grid, its hidden text at the bottom.
            let gap = line.index == table.first ? tableLeadingGap(table) : 0
            let height = delimiter ? Self.hiddenLineHeight : 1 + gap
            ps.minimumLineHeight = height
            ps.maximumLineHeight = height
            ps.paragraphSpacing = delimiter ? 0 : max(0, (overlayHeights[line.index] ?? p.pitch) - 1)
            var hidden = p.hiddenAttributes
            hidden[.paragraphStyle] = ps
            hidden[.backgroundColor] = PlatformColor.clear
            hidden[.strikethroughStyle] = 0
            hidden[.underlineStyle] = 0
            hidden[.link] = nil
            storage.setAttributes(hidden, range: para)
            return
        }
        // Overlay lines (image, URL) collapse to a hairline unless the caret is on them;
        // the reserved block height stays a whole number of ruled lines either way.
        let isOverlay: Bool = {
            switch line.kind { case .imageLine, .fileLine, .urlLine: return true; default: return false }
        }()
        let collapsed = isOverlay && forcedRevealLine != line.index
        if collapsed { ps.minimumLineHeight = 1; ps.maximumLineHeight = 1 }
        if let total = overlayHeights[line.index] {
            ps.paragraphSpacing = max(0, total - (collapsed ? 1 : p.pitch))
        }
        var base: [NSAttributedString.Key: Any] = [.font: p.body, .foregroundColor: p.ink, .paragraphStyle: ps,
                                                    .backgroundColor: PlatformColor.clear, .strikethroughStyle: 0, .underlineStyle: 0]
        base[.link] = nil
        let text = line.text as NSString
        func abs(_ r: NSRange) -> NSRange { NSRange(location: line.range.location + r.location, length: r.length) }
        func set(_ attrs: [NSAttributedString.Key: Any], _ r: NSRange) {
            let a = abs(r)
            guard a.location + a.length <= storage.length else { return }
            storage.addAttributes(attrs, range: a)
        }

        // Syntax is hidden unless the selection touches it (`revealedSyntax`), when it shows
        // dimmed; a fence line shows whole while the caret is on it, since the language is typed
        // after the marks. Image and URL lines are different: the caret rests only at their end,
        // selecting the block, so they reveal only when asked from the picture's or card's badge.
        let reveal = isOverlay ? forcedRevealLine == line.index : activeLines.contains(line.index)
        let shown = revealedSyntax[line.index] ?? []
        let dimmed: [NSAttributedString.Key: Any] = [.foregroundColor: p.dimInk]
        func syntaxAttrs(_ r: NSRange) -> [NSAttributedString.Key: Any] {
            shown.contains(where: { NSEqualRanges($0, r) }) ? dimmed : p.hiddenAttributes
        }
        let inlineRange = Self.inlineRange(of: line)
        switch line.kind {
        case .heading(let level):
            base[.font] = p.headings[min(level, p.headings.count) - 1]
            // Headings are written in the accent colour, every level (a daily note's date included).
            base[.foregroundColor] = p.accent
            storage.setAttributes(base, range: para)
            let hashes = Self.match(Self.headingMarker, in: line.text)
            if hashes.location != NSNotFound { set(syntaxAttrs(hashes), hashes) }
        case .fenceOpen(let lang):
            language = lang; inBlockComment = false
            base[.font] = p.mono; base[.foregroundColor] = p.dimInk
            storage.setAttributes(base, range: para)
            if !reveal { set(p.hiddenAttributes, NSRange(location: 0, length: text.length)) }
            return
        case .fenceClose:
            base[.font] = p.mono; base[.foregroundColor] = p.dimInk
            storage.setAttributes(base, range: para)
            if !reveal { set(p.hiddenAttributes, NSRange(location: 0, length: text.length)) }
            return
        case .fenceInside:
            base[.font] = p.mono
            storage.setAttributes(base, range: para)
            for (token, r) in CodeHighlighter.tokens(in: line.text, language: language, inBlockComment: &inBlockComment) {
                set([.foregroundColor: p.codeColor(for: token)], r)
            }
            return
        case .quote:
            base[.font] = p.italic; base[.foregroundColor] = p.ink.withAlphaComponent(0.8)
            ps.firstLineHeadIndent = 16; ps.headIndent = 16
            storage.setAttributes(base, range: para)
            let marker = Self.match(Self.quoteMarker, in: line.text)
            if marker.location != NSNotFound {
                let attrs = syntaxAttrs(marker)
                set(attrs[.font] == nil ? attrs.merging([.font: p.body]) { a, _ in a } : attrs, marker)
            }
        case .task(let status):
            if let parsed = TaskLineParser.parse(line.text) {
                // Each level of nesting steps in a tab; wrapped lines hang under the title, not the mark.
                ps.firstLineHeadIndent = nestingIndent(line.text)
                ps.headIndent = ps.firstLineHeadIndent
                    + (text.substring(to: parsed.markOffset + 2) as NSString).size(withAttributes: [.font: p.mono]).width
                    + (" " as NSString).size(withAttributes: [.font: p.body]).width
            }
            storage.setAttributes(base, range: para)
            if let parsed = TaskLineParser.parse(line.text) {
                let prefix = NSRange(location: 0, length: parsed.markOffset + 2)
                set([.font: p.mono, .foregroundColor: status == .notStarted || status == .someday ? p.dimInk : p.accent], prefix)
                #if canImport(AppKit)
                // The `[ ]` is a button: a click cycles the status (`MarkdownTextView.mouseDown`).
                set([.cursor: NSCursor.pointingHand], NSRange(location: parsed.markOffset - 1, length: 3))
                #endif
                let titleStart = prefix.location + prefix.length
                let title = NSRange(location: titleStart, length: text.length - titleStart)
                // The priority marker (`!`, `!!`, `!!!`) shows in its light's colour.
                if let marker = TaskLineParser.priorityRange(in: parsed.title), let color = p.priorityColors[TaskLineParser.priority(in: parsed.title)] {
                    var titleOffset = titleStart
                    while titleOffset < text.length, text.character(at: titleOffset) == 0x20 || text.character(at: titleOffset) == 0x09 { titleOffset += 1 }
                    set([.foregroundColor: color, .font: p.bold], NSRange(location: titleOffset + marker.location, length: marker.length))
                }
                if status == .completed {
                    set([.foregroundColor: p.dimInk, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                         .strikethroughColor: p.dimInk], title)
                }
                if let hl = p.highlighter[status], hl.cgColor.alpha > 0 {
                    let trimmed = NSRange(location: titleStart + 1, length: max(0, title.length - 1))
                    set([.backgroundColor: hl], trimmed)
                }
            }
        case .listItem:
            let prefix = LinePrefix.parse(line.text)
            if let prefix {
                // Each level of nesting steps in a tab; wrapped lines hang under the item's text.
                ps.firstLineHeadIndent = nestingIndent(line.text)
                ps.headIndent = ps.firstLineHeadIndent + (text.substring(to: prefix.length) as NSString).size(withAttributes: [.font: p.body]).width
            }
            storage.setAttributes(base, range: para)
            // A task with no title yet (`- [ ] `) is not a task to the index, but it looks like one.
            if let prefix, case .task(_, let status) = prefix.kind {
                set([.font: p.mono, .foregroundColor: status == .notStarted || status == .someday ? p.dimInk : p.accent],
                    NSRange(location: 0, length: prefix.length))
                return
            }
            let bullet = Self.match(Self.listMarker, in: line.text)
            if bullet.location != NSNotFound {
                set([.foregroundColor: p.accent], bullet)
                // A dash, star or plus is drawn as a dot over the text (`EditorDecorations.drawBullets`); the
                // character itself shows, dimmed, only while the caret touches it (`revealedMarkers`), so
                // the dot appears as soon as the space after it is typed.
                if let prefix, case .bullet = prefix.kind {
                    let marker = NSRange(location: (prefix.indent as NSString).length, length: 1)
                    let markerShown = revealedMarkers.contains(line.index)
                    set(markerShown ? [.foregroundColor: p.dimInk] : [.foregroundColor: PlatformColor.clear], marker)
                }
            }
        case .imageLine, .fileLine:
            // The picture (or the file's page) is the content: the markdown shows only while the caret is on the line.
            base[.foregroundColor] = p.dimInk
            base[.font] = p.mono.withSize(11)
            storage.setAttributes(base, range: para)
            if !reveal { set(p.hiddenAttributes, NSRange(location: 0, length: text.length)) }
            return
        case .urlLine(let url):
            // Same for bare URLs: the card stands in for the address.
            base[.font] = p.mono.withSize(11)
            storage.setAttributes(base, range: para)
            if reveal {
                set([.foregroundColor: p.accent, .link: url], NSRange(location: 0, length: text.length))
            } else {
                set(p.hiddenAttributes, NSRange(location: 0, length: text.length))
            }
            return
        case .rule:
            // Drawn as a line across the column (`EditorDecorations.drawRules`) as soon as it is
            // typed; the dashes show only with the caret inside them.
            base[.foregroundColor] = p.dimInk
            storage.setAttributes(base, range: para)
            set(syntaxAttrs(NSRange(location: 0, length: text.length)), NSRange(location: 0, length: text.length))
            return
        case .blank, .plain:
            storage.setAttributes(base, range: para)
        }

        // Inline spans.
        guard inlineRange.length > 0 else { return }
        let sub = text.substring(with: inlineRange)
        let shownInline = shown.map { NSRange(location: $0.location - inlineRange.location, length: $0.length) }
        for (r, attrs) in Self.inlineAttributes(in: sub, palette: p, shown: shownInline) {
            set(attrs, NSRange(location: inlineRange.location + r.location, length: r.length))
        }
    }

    /// The attributes the inline spans of `text` take (bold, code, links, tags…), in order, as
    /// ranges within it. A span's delimiters are hidden unless their range is in `shown`, when
    /// they show dimmed. The note's lines and a table's cells are both styled from this.
    static func inlineAttributes(in text: String, palette p: EditorPalette, shown: [NSRange]) -> [(NSRange, [NSAttributedString.Key: Any])] {
        var out: [(NSRange, [NSAttributedString.Key: Any])] = []
        let dimmed: [NSAttributedString.Key: Any] = [.foregroundColor: p.dimInk]
        for t in InlineTokenizer.tokenize(text) {
            switch t.kind {
            case .bold: out.append((t.content, [.font: p.bold]))
            case .italic: out.append((t.content, [.font: p.italic]))
            case .boldItalic: out.append((t.content, [.font: p.boldItalic]))
            case .code: out.append((t.content, [.font: p.mono, .backgroundColor: p.codeBackground]))
            case .strikethrough: out.append((t.content, [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: p.dimInk]))
            case .highlight: out.append((t.content, [.backgroundColor: p.marker]))
            case .link(let url): out.append((t.content, [.foregroundColor: p.accent, .link: url]))
            case .url(let url): out.append((t.range, [.foregroundColor: p.accent, .link: url]))
            case .tag: out.append((t.range, [.foregroundColor: p.accent, .backgroundColor: p.tagBackground]))
            }
            for s in t.syntax { out.append((s, shown.contains(where: { NSEqualRanges($0, s) }) ? dimmed : p.hiddenAttributes)) }
        }
        return out
    }

    /// The delimiters of the spans of `text` that a selection within it touches: a caret strictly
    /// inside a span, or a selection crossing it (the rule `syntaxUnderSelection` keeps for lines).
    static func shownSyntax(in text: String, selection: NSRange?) -> [NSRange] {
        guard let r = selection else { return [] }
        var shown: [NSRange] = []
        for t in InlineTokenizer.tokenize(text) where !t.syntax.isEmpty {
            let touched = r.length == 0 ? r.location > t.range.location && r.location < t.range.location + t.range.length
                : NSIntersectionRange(r, t.range).length > 0
            if touched { shown += t.syntax }
        }
        return shown
    }

    /// One table cell as the grid draws it: the cell's own characters, one for one, so an offset
    /// in the string is an offset in the note, styled as the same text would be on a line of its
    /// own. Spans show their delimiters only under `selection` (the note's selection, within the
    /// cell); the backslash of a `\|` is hidden.
    func cellString(_ text: String, header: Bool, alignment: NSTextAlignment, selection: NSRange?) -> NSAttributedString {
        let p = palette
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = p.pitch
        ps.maximumLineHeight = p.pitch
        ps.alignment = alignment
        let out = NSMutableAttributedString(string: text, attributes: [.font: header ? p.bold : p.body, .foregroundColor: p.ink, .paragraphStyle: ps])
        for (r, attrs) in Self.inlineAttributes(in: text, palette: p, shown: Self.shownSyntax(in: text, selection: selection)) {
            var attrs = attrs
            // A link is drawn as one; a click in a cell places the caret (the grid takes no clicks for it).
            attrs[.link] = nil
            if !attrs.isEmpty { out.addAttributes(attrs, range: r) }
        }
        let ns = text as NSString
        var search = NSRange(location: 0, length: ns.length)
        while search.length > 1 {
            let found = ns.range(of: "\\|", range: search)
            guard found.location != NSNotFound else { break }
            out.addAttributes(p.hiddenAttributes, range: NSRange(location: found.location, length: 1))
            search = NSRange(location: found.location + 2, length: ns.length - found.location - 2)
        }
        return out
    }
}

extension EditorPalette {
    func codeColor(for token: CodeHighlighter.Token) -> PlatformColor {
        switch token {
        case .keyword: return accent
        case .string: return (isDark ? RGBA(0.70, 0.82, 0.55) : RGBA(0.30, 0.50, 0.22)).platformColor
        case .comment: return dimInk
        case .number: return (isDark ? RGBA(0.75, 0.65, 0.95) : RGBA(0.42, 0.30, 0.65)).platformColor
        case .type: return (isDark ? RGBA(0.55, 0.78, 0.90) : RGBA(0.15, 0.42, 0.62)).platformColor
        }
    }
}
