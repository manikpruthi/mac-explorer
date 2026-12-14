import AppKit
import QuickLookUI

/// Windows-style preview pane. The Quick Look view is only created while the pane is open and is
/// closed (releasing its renderer) when the pane goes away or the selection can't be previewed.
/// While Quick Look generates the real preview, the cached poster thumbnail is shown so the
/// pane paints instantly, the way Finder's preview does.
@MainActor
final class PreviewPaneView: ThemedView {
    var onClose: (() -> Void)?

    private let headLabel = makeLabel("Preview", size: 12, weight: .semibold, color: Theme.textSecondary)
    private let closeButton = HoverButton(title: "", image: "xmark")
    private let placeholderIcon = NSImageView()
    private let placeholderLabel = makeLabel("", size: 12.5, color: Theme.textSecondary, lines: 4)
    private var quickLookView: QLPreviewView?
    private var shownPath: String?
    /// Poster shown under the Quick Look view while it spins up. Stays until the real
    /// preview arrives, so fast arrowing never flashes a blank pane.
    private let posterView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = Theme.content
        closeButton.imagePosition = .imageOnly
        closeButton.cornerRadius = 3
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.toolTip = "Close preview pane"
        placeholderIcon.imageScaling = .scaleProportionallyUpOrDown
        placeholderLabel.alignment = .center
        posterView.imageScaling = .scaleProportionallyUpOrDown
        posterView.isHidden = true
        [headLabel, closeButton, placeholderIcon, placeholderLabel, posterView].forEach { addSubview($0) }
        showPlaceholder("Select a file to preview its contents.", icon: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Releases the Quick Look renderer. Call before removing the pane.
    func tearDown() {
        releaseQuickLook()
    }

    func update(entries: [FileEntry]) {
        guard entries.count == 1, let entry = entries.first else {
            shownPath = nil
            releaseQuickLook()
            showPlaceholder(
                entries.isEmpty ? "Select a file to preview its contents." : "\(entries.count) items selected.",
                icon: nil
            )
            return
        }
        guard entry.path != shownPath else { return }
        shownPath = entry.path
        if entry.isDirectory && entry.kind != .app {
            releaseQuickLook()
            showPlaceholder(entry.name, icon: IconService.shared.fileIcon(for: entry, size: 96))
            return
        }
        // No debounce: show the poster right away and point the reused Quick Look view
        // at the file in the same beat. Arrow keys would otherwise each restart a timer
        // and the pane would only ever trail the selection.
        showPoster(entry)
        showQuickLook(entry)
    }

    private func showPoster(_ entry: FileEntry) {
        guard FileKinds.supportsThumbnail(entry.kind) else {
            posterView.isHidden = true
            return
        }
        let known = IconService.shared.cachedThumbnail(for: entry, size: 480)
        posterView.image = known ?? IconService.shared.fileIcon(for: entry, size: 96)
        posterView.isHidden = false
        guard known == nil else { return }
        let path = entry.path
        IconService.shared.thumbnail(for: entry, size: 480) { [weak self] image in
            guard let self, let image, self.shownPath == path else { return }
            self.posterView.image = image
        }
    }

    private func showQuickLook(_ entry: FileEntry) {
        let view: QLPreviewView
        if let quickLookView {
            view = quickLookView
        } else {
            guard let created = QLPreviewView(frame: previewFrame(), style: .normal) else {
                showPlaceholder("No preview available.", icon: IconService.shared.fileIcon(for: entry, size: 96))
                return
            }
            created.autostarts = true
            created.shouldCloseWithWindow = true
            // The poster stays visible above the view until Quick Look first paints,
            // so the video plugin's seek-and-decode never shows as a blank pane.
            created.alphaValue = 0
            addSubview(created)
            quickLookView = created
            view = created
        }
        placeholderIcon.isHidden = true
        placeholderLabel.isHidden = true
        if posterView.isHidden {
            view.alphaValue = 1
        }
        view.isHidden = false
        view.previewItem = URL(fileURLWithPath: entry.path) as NSURL
        revealWhenReady(view)
    }

    /// Quick Look paints asynchronously and exposes no "ready" signal; its preview
    /// content arrives as subviews. Fade the view in once it has some so the poster
    /// hands off without a blank flash. A bounded wait keeps files Quick Look cannot
    /// preview from staying hidden behind the poster forever.
    private func revealWhenReady(_ view: QLPreviewView) {
        let path = shownPath
        var attempts = 0
        func poll() {
            guard self.quickLookView === view, self.shownPath == path else { return }
            attempts += 1
            if !view.subviews.isEmpty {
                view.alphaValue = 1
                posterView.isHidden = true
                return
            }
            if attempts >= 20 {
                // Still nothing after a second: show whatever Quick Look has.
                view.alphaValue = 1
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
    }

    private func releaseQuickLook() {
        posterView.isHidden = true
        posterView.image = nil
        guard let quickLookView else { return }
        quickLookView.previewItem = nil
        quickLookView.close()
        quickLookView.removeFromSuperview()
        self.quickLookView = nil
    }

    private func showPlaceholder(_ text: String, icon: NSImage?) {
        quickLookView?.isHidden = true
        posterView.isHidden = true
        placeholderIcon.image = icon
        placeholderIcon.isHidden = icon == nil
        placeholderLabel.stringValue = text
        placeholderLabel.isHidden = false
        needsLayout = true
    }

    private func previewFrame() -> NSRect {
        NSRect(x: 8, y: 40, width: max(0, bounds.width - 16), height: max(0, bounds.height - 48))
    }

    override func layout() {
        super.layout()
        let padding: CGFloat = 16
        headLabel.frame = NSRect(x: padding, y: 14, width: bounds.width - 70, height: 16)
        closeButton.frame = NSRect(x: bounds.width - padding - 24, y: 8, width: 24, height: 24)
        quickLookView?.frame = previewFrame()
        posterView.frame = previewFrame()
        let hasIcon = !placeholderIcon.isHidden
        let centerY = 40 + (bounds.height - 40) / 2
        placeholderIcon.frame = NSRect(x: (bounds.width - 96) / 2, y: centerY - 70, width: 96, height: 96)
        placeholderLabel.frame = NSRect(
            x: padding,
            y: hasIcon ? centerY + 34 : centerY - 20,
            width: bounds.width - padding * 2,
            height: 54
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Theme.hairline.setStroke()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 0.5, y: 0))
        path.line(to: NSPoint(x: 0.5, y: bounds.height))
        path.lineWidth = 1
        path.stroke()
    }

    @objc private func closePressed() { onClose?() }
}
