import Foundation

/// A note's pictures are linked relative to the note's own folder
/// (`../Attachments/misc/a.png`), so a note filed somewhere else has those links
/// written again for where it now is, or they would point at nothing.
public enum RelativeLinks {
    /// The link from a note at `notePath` (relative to the notebook's root) to a file at
    /// `targetPath` (likewise): "../../Attachments/misc/a.png".
    public static func link(from notePath: String, to targetPath: String) -> String {
        let dir = Array(components(notePath).dropLast())
        let target = components(targetPath)
        var common = 0
        while common < dir.count, common < target.count - 1, dir[common] == target[common] { common += 1 }
        return (Array(repeating: "..", count: dir.count - common) + target[common...]).joined(separator: "/")
    }

    /// Where a link written in the note at `notePath` points, relative to the notebook's
    /// root; nil for a web address, an absolute path, or a link that leaves the notebook.
    public static func target(of link: String, in notePath: String) -> String? {
        guard !link.isEmpty, !link.hasPrefix("/"), !link.hasPrefix("#"), !hasScheme(link) else { return nil }
        var out = Array(components(notePath).dropLast())
        for part in link.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..":
                guard !out.isEmpty else { return nil }
                out.removeLast()
            default: out.append(String(part))
            }
        }
        return out.isEmpty ? nil : out.joined(separator: "/")
    }

    /// `text` with every picture or attached file line's link rewritten for a note moved from `oldPath` to
    /// `newPath` (both relative to the notebook's root). When a whole folder moved
    /// (`folder`), a picture inside it moved too and is followed to where it now is.
    /// Only lines that are a picture or a file are touched: never code, never prose.
    public static func relinked(_ text: String, noteMovedFrom oldPath: String, to newPath: String,
                                folder: (from: String, to: String)? = nil) -> String {
        guard components(oldPath).dropLast() != components(newPath).dropLast() else { return text }
        var out = text as NSString
        // Last line first, so the ranges of the lines above stay true.
        for line in BlockMap.scan(text).lines.reversed() {
            let link: String
            switch line.kind {
            case .imageLine(_, let path), .fileLine(_, let path): link = path
            default: continue
            }
            guard var target = Self.target(of: link, in: oldPath) else { continue }
            if let folder, target.hasPrefix(folder.from + "/") {
                target = folder.to + target.dropFirst(folder.from.count)
            }
            let fresh = Self.link(from: newPath, to: target)
            guard fresh != link else { continue }
            let within = (line.text as NSString).range(of: "](" + link)
            guard within.location != NSNotFound else { continue }
            let range = NSRange(location: line.range.location + within.location + 2, length: (link as NSString).length)
            out = out.replacingCharacters(in: range, with: fresh) as NSString
        }
        return out as String
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    /// "https:", "data:", "file:" and the like.
    private static func hasScheme(_ link: String) -> Bool {
        guard let colon = link.firstIndex(of: ":"), let first = link.first, first.isLetter else { return false }
        return link[..<colon].allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }
}
