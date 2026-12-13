import AppKit

/// Windows-style copy/move dialog: a title, a determinate bar, the item being copied, time and
/// items remaining, and a Cancel button. Closes itself when the transfer finishes.
@MainActor
final class TransferOverlay: OverlayView {
    /// Called when the user cancels, or when the overlay leaves the window while still running.
    var onCancel: (() -> Void)?

    private let titleLabel: NSTextField
    private let percentLabel = makeLabel("", size: 12, color: Theme.textSecondary)
    private let bar = TransferBarView()
    private let nameLabel = makeLabel("", size: 12)
    private let timeLabel = makeLabel("", size: 12, color: Theme.textSecondary)
    private let itemsLabel = makeLabel("", size: 12, color: Theme.textSecondary)
    private let cancelButton = HoverButton(title: "Cancel")
    private var lastSample: (date: Date, bytes: Int64)?
    private var rate: Double = 0
    private var cancelling = false

    init(move: Bool, sources: [String], destination: String) {
        titleLabel = makeLabel(
            (move ? "Moving " : "Copying ") + FormatTools.plural(sources.count, "item"),
            size: 15,
            weight: .semibold
        )
        super.init(cardSize: NSSize(width: 480, height: 228))
        dismissOnOutsideClick = false

        let parents = Set(sources.map { PathTools.dirname($0) })
        let from = parents.count == 1 ? "“\(PathTools.basename(parents.first ?? ""))”" : "multiple locations"
        let subtitle = makeLabel(
            "From \(from) to “\(PathTools.basename(destination))”",
            size: 12,
            color: Theme.textSecondary
        )

        cancelButton.isBordered = true
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)

        [titleLabel, percentLabel, subtitle, bar, nameLabel, timeLabel, itemsLabel, cancelButton]
            .forEach { card.addSubview($0) }

        let padding: CGFloat = 24
        let inner = cardSize.width - padding * 2
        titleLabel.frame = NSRect(x: padding, y: 18, width: inner - 60, height: 20)
        percentLabel.alignment = .right
        percentLabel.frame = NSRect(x: cardSize.width - padding - 60, y: 19, width: 60, height: 18)
        subtitle.frame = NSRect(x: padding, y: 44, width: inner, height: 16)
        bar.frame = NSRect(x: padding, y: 72, width: inner, height: 8)
        nameLabel.frame = NSRect(x: padding, y: 94, width: inner, height: 16)
        timeLabel.frame = NSRect(x: padding, y: 116, width: inner, height: 16)
        itemsLabel.frame = NSRect(x: padding, y: 138, width: inner, height: 16)
        layoutButtons()

        update(TransferProgress(itemsTotal: 0, itemsDone: 0, bytesTotal: 0, bytesDone: 0, currentName: "", isPreparing: true))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil { onCancel?() }
    }

    private func layoutButtons() {
        layoutButtonRow([cancelButton], trailing: cardSize.width - 18, y: cardSize.height - 46, minimumWidth: 96)
    }

    func update(_ progress: TransferProgress) {
        guard !cancelling else { return }
        if progress.isPreparing {
            bar.fraction = 0
            percentLabel.stringValue = ""
            nameLabel.stringValue = "Preparing…"
            timeLabel.stringValue = ""
            itemsLabel.stringValue = ""
            return
        }

        let fraction: Double
        if progress.bytesTotal > 0 {
            fraction = Double(progress.bytesDone) / Double(progress.bytesTotal)
        } else if progress.itemsTotal > 0 {
            fraction = Double(progress.itemsDone) / Double(progress.itemsTotal)
        } else {
            fraction = 1
        }
        bar.fraction = min(1, max(0, fraction))
        percentLabel.stringValue = "\(Int((bar.fraction * 100).rounded()))%"

        let bytesLeft = max(0, progress.bytesTotal - progress.bytesDone)
        let itemsLeft = max(0, progress.itemsTotal - progress.itemsDone)
        sampleRate(bytesDone: progress.bytesDone)
        nameLabel.stringValue = progress.currentName.isEmpty ? "" : "Name: \(progress.currentName)"
        timeLabel.stringValue = "Time remaining: " + remainingText(bytesLeft: bytesLeft)
        itemsLabel.stringValue = "Items remaining: \(itemsLeft) (\(FormatTools.bytes(bytesLeft)))"
    }

    func requestCancel() {
        guard !cancelling else { return }
        cancelling = true
        cancelButton.title = "Cancelling…"
        cancelButton.isEnabled = false
        layoutButtons()
        onCancel?()
    }

    @objc private func cancelPressed() {
        requestCancel()
    }

    private func sampleRate(bytesDone: Int64) {
        let now = Date()
        defer { lastSample = (now, bytesDone) }
        guard let last = lastSample else { return }
        let elapsed = now.timeIntervalSince(last.date)
        guard elapsed > 0.05 else { return }
        let instant = Double(bytesDone - last.bytes) / elapsed
        guard instant > 0 else { return }
        rate = rate == 0 ? instant : rate * 0.6 + instant * 0.4
    }

    private func remainingText(bytesLeft: Int64) -> String {
        guard bytesLeft > 0 else { return "About 0 seconds" }
        guard rate > 0 else { return "Calculating…" }
        let seconds = Double(bytesLeft) / rate
        if seconds < 60 {
            let value = max(1, Int(seconds.rounded()))
            return value == 1 ? "About 1 second" : "About \(value) seconds"
        }
        if seconds < 3600 {
            let minutes = max(1, Int((seconds / 60).rounded()))
            return minutes == 1 ? "About 1 minute" : "About \(minutes) minutes"
        }
        let hours = max(1, Int((seconds / 3600).rounded()))
        return hours == 1 ? "About 1 hour" : "About \(hours) hours"
    }
}

@MainActor
final class TransferBarView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }

    nonisolated override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        Theme.resolved(Theme.controlBackground, for: effectiveAppearance).setFill()
        track.fill()
        Theme.resolved(Theme.controlBorder, for: effectiveAppearance).setStroke()
        track.lineWidth = 1
        track.stroke()
        guard fraction > 0 else { return }
        let width = max(bounds.height, bounds.width * min(1, fraction))
        let fill = NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
            xRadius: radius,
            yRadius: radius
        )
        Theme.resolved(Theme.accent, for: effectiveAppearance).setFill()
        fill.fill()
    }
}
