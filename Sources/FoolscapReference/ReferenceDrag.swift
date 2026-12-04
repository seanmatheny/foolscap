import Foundation
import UniformTypeIdentifiers
import CoreTransferable

extension UTType {
    /// Declared in both apps' Info.plist, beside the task drag's type.
    static let foolscapReferenceItem = UTType(exportedAs: "com.seanmatheny.foolscap.reference-item")
}

/// What a drag off the Reference shelf carries: a note or a folder, by its path
/// relative to `Reference/`. The drop looks it up again, so a stale drag moves nothing.
public struct ReferenceDrag: Codable, Hashable, Sendable, Transferable {
    public enum Kind: String, Codable, Sendable { case note, folder }
    public var kind: Kind
    public var key: String

    public init(kind: Kind, key: String) { self.kind = kind; self.key = key }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .foolscapReferenceItem)
    }
}
