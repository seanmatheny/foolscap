import Foundation
import FoolscapCore

/// A markdown file or a TextBundle (textbundle.org: a folder holding `text.md`, or
/// `text.markdown`/`text.txt`, an `info.json` and the pictures under `assets/`) read to
/// become a note. The pictures it links are copied into the notebook's
/// `Attachments/misc/` and their links written for where the note will live, as a
/// picture pasted into a note would be; the file read is never changed.
public struct NoteImport: Sendable {
    /// The file or bundle's name without its extension: the note's title.
    public var title: String
    /// The note's text, read as it is (line endings made `\n`, a byte-order mark dropped).
    public var text: String
    /// What relative links in the text are read against: the bundle, or the file's folder.
    public var baseDirectory: URL
    public var isTextBundle: Bool

    public enum Failure: LocalizedError, Equatable {
        case noText(String)
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .noText(let name): return "“\(name)” has no text file inside it."
            case .unreadable(let name): return "“\(name)” is not text Foolscap can read."
            }
        }
    }

    public static let textBundleExtension = "textbundle"
    /// The extensions a plain markdown file may have.
    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "txt", "text"]

    public static func canImport(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == textBundleExtension || markdownExtensions.contains(ext)
    }

    /// Read the file or bundle at `url`.
    public static func read(_ url: URL) throws -> NoteImport {
        let name = url.lastPathComponent
        let title = url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        if url.pathExtension.lowercased() == textBundleExtension {
            let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            // The spec names the text `text.<ext>`; markdown first if a bundle holds two.
            let texts = inside.filter { $0.deletingPathExtension().lastPathComponent.lowercased() == "text" }
                .sorted { rank($0) < rank($1) }
            guard let file = texts.first else { throw Failure.noText(name) }
            return NoteImport(title: title, text: try readText(file, name: name), baseDirectory: url, isTextBundle: true)
        }
        return NoteImport(title: title, text: try readText(url, name: name),
                          baseDirectory: url.deletingLastPathComponent(), isTextBundle: false)
    }

    private static func rank(_ url: URL) -> Int {
        ["md", "markdown", "txt"].firstIndex(of: url.pathExtension.lowercased()) ?? 9
    }

    private static func readText(_ url: URL, name: String) throws -> String {
        let data = try Data(contentsOf: url)
        var text: String
        if let utf8 = String(data: data, encoding: .utf8) { text = utf8 }
        else {
            var used: String.Encoding = .utf8
            guard let other = try? String(contentsOf: url, usedEncoding: &used) else { throw Failure.unreadable(name) }
            text = other
        }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: Pictures

    /// A file the note links that is copied into the notebook.
    public struct Copy: Equatable, Sendable {
        public var source: URL
        /// Where it goes, relative to the notebook's root.
        public var target: String
    }

    /// Where imported pictures go, as a picture pasted into a Reference note does.
    public static let attachmentsDirectory = "Attachments/misc"

    /// The text as it will be written at `notePath` (relative to the notebook's root),
    /// headed with its title when it has no heading of its own at the top, and the files
    /// to copy for it. Every picture (`![alt](link)`) whose link is a file beside the text
    /// is copied; so is a plain link into a TextBundle's `assets/`, which would otherwise
    /// point into a bundle left behind. Web addresses, absolute paths, links to files that
    /// are not there and anything in a code block are left as they are. `taken` says
    /// whether a name is already used in `Attachments/misc/`.
    public func prepared(notePath: String, taken: (String) -> Bool) -> (text: String, copies: [Copy]) {
        var copies: [Copy] = []
        var chosen: [String: String] = [:]     // source path → target
        var used = Set<String>()

        func target(for source: URL) -> String {
            if let known = chosen[source.standardizedFileURL.path] { return known }
            let clean = Self.sanitise(source.lastPathComponent)
            let base = (clean as NSString).deletingPathExtension, ext = (clean as NSString).pathExtension
            var name = clean, n = 2
            while used.contains(name.lowercased()) || taken(name) {
                name = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"; n += 1
            }
            used.insert(name.lowercased())
            let path = Self.attachmentsDirectory + "/" + name
            chosen[source.standardizedFileURL.path] = path
            copies.append(Copy(source: source, target: path))
            return path
        }

        let map = BlockMap.scan(text)
        var out = text as NSString
        // Last line first, so the ranges of the lines above stay true.
        for line in map.lines.reversed() {
            switch line.kind {
            case .fenceOpen, .fenceInside, .fenceClose: continue
            default: break
            }
            let ns = line.text as NSString
            let matches = Self.linkPattern.matches(in: line.text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let isPicture = match.range(at: 1).length > 0
                let linkRange = match.range(at: 2)
                let raw = ns.substring(with: linkRange)
                guard let source = file(linkedAs: raw), isPicture || isAsset(source) else { continue }
                let fresh = RelativeLinks.link(from: notePath, to: target(for: source))
                out = out.replacingCharacters(in: NSRange(location: line.range.location + linkRange.location, length: linkRange.length),
                                              with: fresh) as NSString
            }
        }
        var result = out as String
        if !Self.opensWithHeading(result) {
            result = "# \(title)\n\n" + result.drop { $0 == "\n" }
        }
        if !result.hasSuffix("\n") { result += "\n" }
        return (result, copies.reversed())
    }

    /// `![alt](link "title")` or `[text](<link>)`: group 1 is the `!`, group 2 the link
    /// (inside the angle brackets when it has them), the title left out.
    private static let linkPattern = try! NSRegularExpression(
        pattern: #"(!?)\[(?:[^\]\\]|\\.)*\]\(\s*<?((?<=<)[^>]+|[^\s)<>]+)>?(?:\s+"[^"]*")?\s*\)"#)

    /// The file a link names, when it is a relative link to a file that is there.
    private func file(linkedAs raw: String) -> URL? {
        var link = raw
        if let cut = link.firstIndex(where: { $0 == "#" || $0 == "?" }) { link = String(link[..<cut]) }
        link = link.removingPercentEncoding ?? link
        guard !link.isEmpty, !link.hasPrefix("/"), !link.hasPrefix("~"), !Self.hasScheme(link) else { return nil }
        let url = baseDirectory.appendingPathComponent(link).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return url
    }

    /// "https:", "data:", "file:" and the like.
    private static func hasScheme(_ link: String) -> Bool {
        guard let colon = link.firstIndex(of: ":"), let first = link.first, first.isLetter else { return false }
        return link[..<colon].allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }

    private func isAsset(_ url: URL) -> Bool {
        isTextBundle && url.path.hasPrefix(baseDirectory.standardizedFileURL.path + "/assets/")
    }

    /// The name a copied file is given: what pasted pictures are given, so no link needs escaping.
    static func sanitise(_ name: String) -> String {
        let clean = name.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
        return clean.trimmingCharacters(in: CharacterSet(charactersIn: "-")).isEmpty ? "picture" : clean
    }

    /// Whether the first line with anything on it is a level-one heading.
    static func opensWithHeading(_ text: String) -> Bool {
        guard let first = text.split(separator: "\n", omittingEmptySubsequences: true)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        return first.hasPrefix("# ")
    }
}

extension NotebookLibrary {
    /// Write `source` as a new note at `path` (relative), copying the pictures it links
    /// into the notebook first. Refuses to replace a note that is there.
    public func importNote(_ source: NoteImport, atRelativePath rawPath: String) async throws {
        let path = rawPath.precomposedStringWithCanonicalMapping
        let attachments = folder.url(forRelativePath: NoteImport.attachmentsDirectory)
        let prepared = source.prepared(notePath: path) { name in
            FileManager.default.fileExists(atPath: attachments.appendingPathComponent(name).path)
        }
        guard !FileManager.default.fileExists(atPath: folder.url(forRelativePath: path).path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let copies = prepared.copies.map { ($0.source, folder.url(forRelativePath: $0.target)) }
        let presenter = watcher
        try await Task.detached(priority: .userInitiated) {
            for (from, to) in copies {
                try FileIO.write(try Data(contentsOf: from), to: to, presenter: presenter)
            }
        }.value
        try await createNote(atRelativePath: path, text: prepared.text)
    }
}
