#if canImport(AppKit)
import AppKit

/// An attached file under its line (`BlockKind.fileLine`): the picture view's frame, selection,
/// resize grip and drag to another line, showing the file's first page or icon, with its name and
/// details on a strip along the bottom. A double click opens the file in its own app (Preview for
/// a PDF); the badges open it, copy it and show the markdown; the menu adds Show in Finder.
final class FileAttachmentView: ResizableImageView {
    let name: String
    var onOpen: (() -> Void)?
    private let openBadge = BadgeView(symbol: "arrow.up.forward.app")
    private let strip = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    /// True while the image is the file's icon, drawn at its own size in the middle.
    var showsIcon = false { didSet { imageView.imageScaling = showsIcon ? .scaleProportionallyDown : .scaleProportionallyUpOrDown } }

    override var badges: [BadgeView] { [resizeBadge, pathBadge, copyBadge, openBadge] }

    init(name: String, size: NSSize, path: String) {
        self.name = name
        super.init(image: nil, size: size, path: path)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.6).cgColor
        strip.material = .hudWindow
        strip.blendingMode = .withinWindow
        strip.state = .active
        strip.appearance = NSAppearance(named: .vibrantDark)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        strip.addSubview(label)
        addSubview(strip, positioned: .below, relativeTo: resizeBadge)
        openBadge.toolTip = "Open"
        openBadge.onClick = { [weak self] in self?.onOpen?() }
        copyBadge.toolTip = "Copy file"
        toolTip = name
        setDetails(nil)
        layoutBadges()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The strip's text: the name, then the details ("12 pages · 1.2 MB") once they are known.
    func setDetails(_ details: String?) {
        let shown = (details?.isEmpty ?? true) ? name : "\(name)  ·  \(details!)"
        label.stringValue = shown
        label.toolTip = shown
    }

    override func layoutBadges() {
        super.layoutBadges()
        openBadge.frame = NSRect(x: bounds.maxX - 84, y: bounds.maxY - 28, width: 22, height: 22)
        // y-up, as the badges are laid out: the strip along the bottom, under the resize grip.
        strip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 22)
        label.frame = NSRect(x: 8, y: 3, width: max(0, bounds.width - 44), height: 16)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onSelect?(); onOpen?(); return }
        super.mouseDown(with: event)
    }

    @objc private func open(_ sender: Any?) { onOpen?() }

    override func menu(for event: NSEvent) -> NSMenu? {
        onSelect?()
        let menu = NSMenu()
        menu.addItem(withTitle: "Open", action: #selector(open(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy File", action: #selector(copy(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show in Finder", action: #selector(showInFinder(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Markdown", action: #selector(revealMarkdown(_:)), keyEquivalent: "").target = self
        return menu
    }
}

#else
import UIKit

/// The phone's attached file: the picture view's frame and selection, the first page or icon, and
/// the name strip. A tap selects it, a double tap opens it in Quick Look (whose share button offers
/// the apps that take it), a long press offers Open, Copy File and Show Markdown.
final class FileAttachmentView: ResizableImageView {
    let name: String
    var onOpen: (() -> Void)?
    private let strip = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let label = UILabel()
    var showsIcon = false { didSet { imageView.contentMode = showsIcon ? .center : .scaleAspectFit } }

    init(name: String, size: CGSize, path: String) {
        self.name = name
        super.init(image: nil, size: size, path: path)
        backgroundColor = UIColor.white.withAlphaComponent(0.6)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingMiddle
        strip.contentView.addSubview(label)
        addSubview(strip)
        let double = UITapGestureRecognizer(target: self, action: #selector(openTapped))
        double.numberOfTapsRequired = 2
        for single in gestureRecognizers ?? [] where single is UITapGestureRecognizer { single.require(toFail: double) }
        addGestureRecognizer(double)
        setDetails(nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setDetails(_ details: String?) {
        label.text = (details?.isEmpty ?? true) ? name : "\(name)  ·  \(details!)"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        strip.frame = CGRect(x: 0, y: bounds.height - 22, width: bounds.width, height: 22)
        label.frame = CGRect(x: 8, y: 3, width: max(0, bounds.width - 16), height: 16)
    }

    @objc private func openTapped() { onSelect?(); onOpen?() }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        onSelect?()
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Open", image: UIImage(systemName: "eye")) { _ in self?.onOpen?() },
                UIAction(title: "Copy File", image: UIImage(systemName: "doc.on.doc")) { _ in _ = self?.onCopy?() },
                UIAction(title: "Show Markdown", image: UIImage(systemName: "doc.text")) { _ in self?.onReveal?() },
            ])
        }
    }
}
#endif
