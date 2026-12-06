#if canImport(AppKit)
import AppKit
#else
import UIKit
import UniformTypeIdentifiers
#endif

/// Copies a secret so clipboard managers leave it alone (the `ConcealedType`
/// convention they honour) and clears it again after a while, unless something
/// else has been copied since. On the phone the system does the clearing (an
/// expiry on the item) and the copy stays on the device (no Universal Clipboard).
@MainActor
public enum ConcealedPasteboard {
    public static let clearAfter: TimeInterval = 30
    #if canImport(AppKit)
    /// The pasteboard's change count just after our last copy, so a lock or quit
    /// clears a secret still on it and leaves anything copied since alone.
    private static var lastCopy: Int?
    #endif

    #if canImport(AppKit)
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    public static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.string, concealedType], owner: nil)
        pb.setString(text, forType: .string)
        pb.setString("", forType: concealedType)
        let count = pb.changeCount
        lastCopy = count
        DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) {
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        }
    }

    /// The vault locked or the app is quitting: a secret copied in the last 30 s goes
    /// now rather than outliving the app (the timer above dies with it).
    public static func clearIfOurs() {
        guard let count = lastCopy else { return }
        lastCopy = nil
        if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
    }
    #else
    public static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(clearAfter)])
    }

    /// Nothing on the phone: the vault locks as the app goes to the background, which
    /// is when a copied password is on its way into another app; the item's expiry
    /// clears it.
    public static func clearIfOurs() {}
    #endif
}
