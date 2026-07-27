import AppKit
import ClaudeMeterCore

enum IconState: Equatable, Hashable {
    case normal
    case warn
    case critical
    /// No fresh data: keychain/API failure, or the last success is too old.
    case disconnected

    init(_ severity: Severity) {
        switch severity {
        case .normal: self = .normal
        case .warn: self = .warn
        case .critical: self = .critical
        }
    }
}

@MainActor
enum IconRenderer {
    private static let pointSize = NSSize(width: 18, height: 18)
    private static var cache: [IconState: NSImage] = [:]

    /// Clawd (the Claude Code mascot), loaded from the bundled SVG (source of truth).
    private static let baseIcon: NSImage = {
        if let url = Bundle.module.url(forResource: "claude-code-clawd", withExtension: "svg"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        // Keeps the app alive if the resource bundle is damaged.
        return NSImage(systemSymbolName: "asterisk", accessibilityDescription: "Claude usage")
            ?? NSImage(size: pointSize)
    }()

    static func image(for state: IconState) -> NSImage {
        if let cached = cache[state] { return cached }
        let image: NSImage
        switch state {
        case .normal:
            // Template: the system tints it to match light/dark menu bars.
            image = render(tint: nil)
            image.isTemplate = true
        case .warn:
            image = render(tint: .systemOrange)
        case .critical:
            image = render(tint: .systemRed)
        case .disconnected:
            image = render(tint: .systemGray)
        }
        cache[state] = image
        return image
    }

    private static func render(tint: NSColor?) -> NSImage {
        let base = baseIcon
        return NSImage(size: pointSize, flipped: false) { rect in
            // Clawd is wider than tall; aspect-fit so it isn't stretched square.
            var target = rect
            if base.size.width > 0, base.size.height > 0 {
                let aspect = base.size.width / base.size.height
                if aspect > 1 {
                    target.size.height = rect.width / aspect
                    target.origin.y += (rect.height - target.size.height) / 2
                } else if aspect < 1 {
                    target.size.width = rect.height * aspect
                    target.origin.x += (rect.width - target.size.width) / 2
                }
            }
            base.draw(in: target)
            if let tint {
                tint.set()
                rect.fill(using: .sourceAtop)
            }
            return true
        }
    }
}
