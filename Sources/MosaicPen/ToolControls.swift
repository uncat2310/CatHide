import AppKit
import SwiftUI

struct ToolButtonStyle: ButtonStyle {
    let selected: Bool
    let primary: Bool
    let stopping: Bool
    let side: CGFloat
    let extraWidth: CGFloat
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let hovering: Bool?
    let text: Bool
    @Environment(\.tracksInactivePanel) private var inactivePanel
    @State private var inside = false

    // Nonactivating capture panels supply AppKit hover, active windows track their own.
    init(selected: Bool = false, primary: Bool = false, stopping: Bool = false,
         side: CGFloat = 36, extraWidth: CGFloat = 0, hovering: Bool? = nil, text: Bool = false) {
        self.selected = selected
        self.primary = primary
        self.stopping = stopping
        self.side = side
        self.extraWidth = extraWidth
        self.hovering = hovering
        self.text = text
    }

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && enabled
        let active = enabled && (hovering ?? inside)
        let strong = contrast == .increased
        let ink = (hovering != nil || inactivePanel) ? Color(nsColor: .labelColor) : Color.primary
        let fill = primary ? Color.accentColor : selected ? Color.accentColor.opacity(strong ? 0.36 : 0.2) : .clear
        configuration.label
            .foregroundStyle(primary ? Color.white : stopping ? Color.red : ink)
            .scaleEffect(pressed && !reduceMotion ? 0.89 : 1)
            .padding(.horizontal, text ? 10 : 0)
            .frame(width: text ? nil : side + extraWidth - 4, height: side - 4)
            .background(fill, in: Capsule())
            .background(ink.opacity(pressed ? 0.28 : active ? (strong ? 0.24 : 0.16) : 0), in: Capsule())
            .overlay {
                if selected || (active && strong) {
                    if text || extraWidth > 0 {
                        Capsule().strokeBorder(selected ? Color.accentColor : ink, lineWidth: 1.5)
                    } else {
                        Circle().strokeBorder(selected ? Color.accentColor : ink, lineWidth: 1.5)
                    }
                }
                if primary && active {
                    Capsule().fill(Color.black.opacity(pressed ? 0.24 : 0.12))
                }
            }
            .opacity(enabled ? 1 : 0.38)
            .frame(width: text ? nil : side + extraWidth, height: side)
            .contentShape(Rectangle())
            .onHover { if hovering == nil && !inactivePanel { inside = $0 } }
            .background {
                if inactivePanel { PanelHover(inside: $inside) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: pressed)
    }
}

struct ToolDivider: View {
    var body: some View {
        Rectangle().fill(.separator).frame(width: 1, height: 18).accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var tracksInactivePanel = false
}

/// Recording and scrolling panels must respond without stealing the target app's focus.
struct PanelHover: NSViewRepresentable {
    @Binding var inside: Bool

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {
        view.changed = { inside = $0 }
    }

    final class TrackingView: NSView {
        var changed: ((Bool) -> Void)?
        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                owner: self, userInfo: nil))
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
    }
}
