import Foundation

/// What a markdown line is, decided by a single forward scan of the document.
public enum BlockKind: Equatable, Sendable {
    case blank
    case plain
    case heading(level: Int)
    case listItem
    case task(status: TaskStatus)
    case quote
    case fenceOpen(language: String)
    case fenceInside
    case fenceClose
    /// A line that is only an image reference: `![alt](path)`.
    case imageLine(alt: String, path: String)
    /// A line that is only a bare URL.
    case urlLine(String)
    /// A line that is only a link to a file beside the notebook: `[Report.pdf](../Attachments/…/Report.pdf)`
    /// (a relative or absolute path with an extension, no scheme, not a markdown note). The editor
    /// shows the file's first page or icon under it, as a picture's; every other markdown app shows
    /// a working link. The text may end `|width`, as a picture's caption does.
    case fileLine(name: String, path: String)
    case rule
}

public struct ScannedLine: Equatable, Sendable {
    public var index: Int
    /// UTF-16 range of the line's content, excluding the newline.
    public var range: NSRange
    public var kind: BlockKind
    public var text: String
}

/// Line-level structure of a note. Cheap enough to rebuild on every edit for
/// day-sized files; the editor uses it for paragraph styling and the parser
/// for tasks.
public struct BlockMap: Sendable {
    public private(set) var lines: [ScannedLine]
    /// The pipe tables among the lines, in order. A table's lines stay `.plain`: the span is all
    /// that marks them, so nothing that switches over `BlockKind` had to learn about tables.
    public private(set) var tables: [TableSpan]

    public init(lines: [ScannedLine]) {
        self.lines = lines
        tables = Self.tables(in: lines)
    }

    /// The lines of one table: the header at `first`, the delimiter under it, then the body.
    public struct TableSpan: Equatable, Sendable {
        public var first: Int
        public var last: Int
        public init(first: Int, last: Int) { self.first = first; self.last = last }
        public var delimiter: Int { first + 1 }
        public var lines: ClosedRange<Int> { first...last }
        public func contains(_ line: Int) -> Bool { line >= first && line <= last }
    }

    /// A table is a plain line with a pipe, a delimiter line under it with as many cells, and the
    /// plain lines with a pipe that follow. Anything else ends it: a blank line, a heading, a list.
    private static func tables(in lines: [ScannedLine]) -> [TableSpan] {
        var out: [TableSpan] = []
        var i = 0
        while i + 1 < lines.count {
            guard lines[i].kind == .plain, lines[i + 1].kind == .plain, lines[i].text.utf16.contains(0x7C),
                  let alignments = MarkdownTable.alignments(inDelimiter: lines[i + 1].text),
                  MarkdownTable.cells(in: lines[i].text).count == alignments.count else { i += 1; continue }
            var last = i + 1
            while last + 1 < lines.count, lines[last + 1].kind == .plain, MarkdownTable.hasPipe(lines[last + 1].text) { last += 1 }
            out.append(TableSpan(first: i, last: last))
            i = last + 1
        }
        return out
    }

    /// The table line `line` belongs to.
    public func table(containing line: Int) -> TableSpan? {
        var lo = 0, hi = tables.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if line < tables[mid].first { hi = mid - 1 }
            else if line > tables[mid].last { lo = mid + 1 }
            else { return tables[mid] }
        }
        return nil
    }

    private static let imageRegex = try! NSRegularExpression(pattern: #"^\s*!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)\s*$"#)
    // A bare address alone on its line; `<https://…>` is the same link shown as text (an autolink).
    private static let urlRegex = try! NSRegularExpression(pattern: #"^\s*(https?://[^\s<>]+)\s*$"#)
    // A link alone on its line; `fileLink(_:)` decides whether its target is a file.
    private static let linkLineRegex = try! NSRegularExpression(pattern: #"^\s*\[([^\]]+)\]\(([^)\s]+)\)\s*$"#)
    private static let headingRegex = try! NSRegularExpression(pattern: #"^(#{1,6})\s+\S"#)
    // A bare `- ` already counts, so the bullet shows the moment its space is typed.
    private static let listRegex = try! NSRegularExpression(pattern: #"^\s*([-*+]|\d+[.)])(\s+\S|\s+$)"#)
    private static let fenceRegex = try! NSRegularExpression(pattern: #"^\s{0,3}(```+|~~~+)\s*([\w+#.-]*)"#)
    private static let ruleRegex = try! NSRegularExpression(pattern: #"^\s{0,3}([-*_])(\s*\1){2,}\s*$"#)

    public static func scan(_ text: String) -> BlockMap {
        let ns = text as NSString
        var lines: [ScannedLine] = []
        var location = 0
        var index = 0
        var fence: String? = nil
        let length = ns.length
        while true {
            if location >= length {
                // Empty document, or the empty line after a trailing newline.
                lines.append(ScannedLine(index: index, range: NSRange(location: length, length: 0),
                                         kind: classify("", fence: &fence), text: ""))
                break
            }
            var lineEnd = 0, contentsEnd = 0
            ns.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            let range = NSRange(location: location, length: contentsEnd - location)
            let line = ns.substring(with: range)
            lines.append(ScannedLine(index: index, range: range, kind: classify(line, fence: &fence), text: line))
            index += 1
            if lineEnd == contentsEnd { break }   // last line has no newline terminator
            location = lineEnd
        }
        return BlockMap(lines: lines)
    }

    private static func classify(_ line: String, fence: inout String?) -> BlockKind {
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let open = fence {
            if let m = fenceRegex.firstMatch(in: line, range: full),
               ns.substring(with: m.range(at: 1)).hasPrefix(String(open.first!)),
               m.range(at: 1).length >= open.count,
               ns.substring(with: m.range(at: 2)).isEmpty {
                fence = nil
                return .fenceClose
            }
            return .fenceInside
        }
        if let m = fenceRegex.firstMatch(in: line, range: full) {
            fence = ns.substring(with: m.range(at: 1))
            return .fenceOpen(language: ns.substring(with: m.range(at: 2)))
        }
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return .blank }
        if let m = headingRegex.firstMatch(in: line, range: full) { return .heading(level: m.range(at: 1).length) }
        if ruleRegex.firstMatch(in: line, range: full) != nil { return .rule }
        if let m = imageRegex.firstMatch(in: line, range: full) {
            return .imageLine(alt: ns.substring(with: m.range(at: 1)), path: ns.substring(with: m.range(at: 2)))
        }
        if let m = urlRegex.firstMatch(in: line, range: full) { return .urlLine(ns.substring(with: m.range(at: 1))) }
        if let m = linkLineRegex.firstMatch(in: line, range: full), isFileLink(ns.substring(with: m.range(at: 2))) {
            return .fileLine(name: ns.substring(with: m.range(at: 1)), path: ns.substring(with: m.range(at: 2)))
        }
        if line.hasPrefix(">") { return .quote }
        if let task = TaskLineParser.parse(line) { return .task(status: task.status) }
        if listRegex.firstMatch(in: line, range: full) != nil { return .listItem }
        return .plain
    }

    /// Split `alt|400` into the caption and the requested display width.
    public static func imageAlt(_ raw: String) -> (alt: String, width: Double?) {
        guard let bar = raw.lastIndex(of: "|"), let w = Double(raw[raw.index(after: bar)...].trimmingCharacters(in: .whitespaces)), w > 0 else {
            return (raw, nil)
        }
        return (String(raw[..<bar]).trimmingCharacters(in: .whitespaces), w)
    }

    /// True for a link target that names a file: no scheme (`https:`, `mailto:`), not an anchor,
    /// with an extension, and not another note (`.md`, `.markdown`).
    public static func isFileLink(_ target: String) -> Bool {
        guard !target.hasPrefix("#"), !target.hasPrefix("<") else { return false }
        if let colon = target.firstIndex(of: ":"), !target[..<colon].contains("/") { return false }
        let file = target.split(separator: "/").last.map(String.init) ?? target
        let ext = (file as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 12, !["md", "markdown"].contains(ext) else { return false }
        return !(file as NSString).deletingPathExtension.isEmpty
    }

    /// The markdown for a file line: the name shown and an optional display width.
    public static func fileLine(name: String, width: Double?, path: String) -> String {
        let w = width.map { "|\(Int($0.rounded()))" } ?? ""
        let clean = name.replacingOccurrences(of: "]", with: "").replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "\n", with: " ")
        return "[\(clean)\(w)](\(path))"
    }

    /// The markdown for an image line with an optional width.
    public static func imageLine(alt: String, width: Double?, path: String) -> String {
        let w = width.map { "|\(Int($0.rounded()))" } ?? ""
        return "![\(alt)\(w)](\(path))"
    }

    /// The line containing a UTF-16 offset.
    public func line(at offset: Int) -> ScannedLine? {
        var lo = 0, hi = lines.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = lines[mid].range
            if offset < r.location { hi = mid - 1 }
            else if offset > r.location + r.length { lo = mid + 1 }
            else { return lines[mid] }
        }
        return lines.last
    }
}
