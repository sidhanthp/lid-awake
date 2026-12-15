import AppKit

enum LidBuddy: CaseIterable {
    case sleeping, awake, cooling, warning

    var image: NSImage {
        if self == .warning, let warning = NSImage(systemSymbolName: "exclamationmark.triangle",
                                                  accessibilityDescription: "Lid Awake needs attention") {
            return warning
        }
        let icon = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()
            let screen = NSBezierPath(roundedRect: NSRect(x: 3, y: 2.5, width: 16, height: 12),
                                      xRadius: 2.5, yRadius: 2.5)
            screen.lineWidth = 1.75
            screen.stroke()

            let base = NSBezierPath()
            base.lineCapStyle = .round
            base.lineWidth = 2
            base.move(to: NSPoint(x: 1.5, y: 15))
            base.line(to: NSPoint(x: 20.5, y: 15))
            base.stroke()

            let eyes = NSBezierPath()
            eyes.lineWidth = self == .awake ? 2.25 : 1.6
            eyes.lineCapStyle = .round
            eyes.lineJoinStyle = .round
            for x: CGFloat in [8, 14] {
                switch self {
                case .awake:
                    eyes.move(to: NSPoint(x: x, y: 7))
                    eyes.line(to: NSPoint(x: x, y: 9.5))
                case .sleeping:
                    eyes.move(to: NSPoint(x: x - 1.5, y: 8.5))
                    eyes.curve(to: NSPoint(x: x + 1.5, y: 8.5),
                               controlPoint1: NSPoint(x: x - 0.8, y: 10.3),
                               controlPoint2: NSPoint(x: x + 0.8, y: 10.3))
                case .cooling, .warning:
                    let inward: CGFloat = x < 11 ? 1.35 : -1.35
                    eyes.move(to: NSPoint(x: x - inward, y: 6.8))
                    eyes.line(to: NSPoint(x: x + inward, y: 8.5))
                    eyes.line(to: NSPoint(x: x - inward, y: 10.2))
                }
            }
            eyes.stroke()
            return true
        }
        icon.isTemplate = true
        return icon
    }
}
