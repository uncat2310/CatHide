import AppKit

/// The app icon's cat, as a one-colour template for the menu bar: the head outline breaks up
/// into mosaic squares on the right, like the Dock icon. macOS tints it for light / dark bars.
enum MenuBarIcon {
    static func make(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let s = rect.width / 18
            func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * s, y: y * s) }

            let head = NSBezierPath()
            head.move(to: p(11.0, 2.6))
            head.curve(to: p(1.9, 7.2), controlPoint1: p(6.0, 1.7), controlPoint2: p(2.0, 3.6))
            head.curve(to: p(2.7, 12.2), controlPoint1: p(1.8, 9.2), controlPoint2: p(2.1, 10.8))
            head.line(to: p(3.4, 16.0))
            head.line(to: p(6.7, 13.7))
            head.curve(to: p(10.7, 13.7), controlPoint1: p(8.0, 14.2), controlPoint2: p(9.4, 14.2))
            head.line(to: p(13.9, 16.0))
            head.line(to: p(14.3, 11.4))
            head.lineWidth = 1.5 * s
            head.lineCapStyle = .round
            head.lineJoinStyle = .round
            NSColor.black.setStroke()
            head.stroke()

            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 5.4 * s, y: 7.4 * s, width: 2.2 * s, height: 2.2 * s)).fill()

            // Mosaic squares where the right cheek dissolves.
            let squares: [(CGFloat, CGFloat, CGFloat)] = [
                (13.0, 7.6, 2.0),
                (15.6, 9.9, 1.6),
                (11.6, 4.4, 2.0),
                (15.2, 5.4, 1.5),
            ]
            for (x, y, w) in squares {
                NSBezierPath(roundedRect: NSRect(x: x * s, y: y * s, width: w * s, height: w * s), xRadius: 0.3 * s, yRadius: 0.3 * s).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "猫猫藏藏"
        return image
    }
}
