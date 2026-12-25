import MosaicCore
import SwiftUI

struct LiquidGlassZoomControl: View {
    let zoomLabel: String
    let fitTitle: String
    let shortcutStore: ShortcutStore
    let currentDisplayScale: CGFloat
    let onZoomOut: () -> Void
    let onZoomFit: () -> Void
    let onZoomIn: () -> Void
    let onScrubZoom: (CGFloat) -> Void
    var onInteractionChanged: ((Bool) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoverZone: Zone?
    @State private var pressedZone: Zone?
    @State private var isDragging = false
    @State private var dragThumbX: CGFloat = 0
    @State private var dragStartScale: CGFloat = 1.0

    private enum Zone: Equatable {
        case minus
        case fit
        case plus
    }

    private let totalWidth: CGFloat = 104
    private let trackPadding: CGFloat = 2
    private let sideWidth: CGFloat = 28
    private let centerWidth: CGFloat = 44
    private let lensWidth: CGFloat = 34

    var body: some View {
        let innerHeight: CGFloat = 28

        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                zoneView(zone: .minus, width: sideWidth, height: innerHeight) {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                }

                zoneView(zone: .fit, width: centerWidth, height: innerHeight) {
                    Text(zoomLabel)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                }

                zoneView(zone: .plus, width: sideWidth, height: innerHeight) {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .padding(.horizontal, trackPadding)
            .zIndex(1)

            if isDragging {
                LiquidGlassDragLens(
                    width: lensWidth,
                    height: innerHeight,
                    glassScale: 1.06,
                    fallbackScale: 1.04,
                    shadowOpacity: 0.16,
                    shadowRadius: 6
                )
                .offset(x: trackPadding + dragThumbX)
                .allowsHitTesting(false)
                .zIndex(2)
            }
        }
        .frame(width: totalWidth, height: 32)
        .contentShape(Capsule())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case let .active(location):
                hoverZone = zone(forX: location.x)
            case .ended:
                hoverZone = nil
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    let innerWidth = totalWidth - trackPadding * 2
                    let maxOffset = max(0, innerWidth - lensWidth)
                    let clamped = min(maxOffset, max(0, value.location.x - trackPadding - lensWidth * 0.5))

                    if !isDragging && abs(value.translation.width) >= 4 {
                        dragStartScale = max(0.1, currentDisplayScale)
                        onInteractionChanged?(true)
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                            isDragging = true
                            pressedZone = nil
                            dragThumbX = clamped
                        }
                    } else if isDragging {
                        dragThumbX = clamped
                        let targetScale = CanvasNavigationMath.zoomScaleForDrag(
                            baseScale: dragStartScale,
                            translationX: value.translation.width
                        )
                        onScrubZoom(targetScale)
                    } else {
                        pressedZone = zone(forX: value.startLocation.x)
                    }
                }
                .onEnded { value in
                    if !isDragging && abs(value.translation.width) < 4 {
                        switch zone(forX: value.location.x) {
                        case .minus:
                            onZoomOut()
                        case .fit:
                            onZoomFit()
                        case .plus:
                            onZoomIn()
                        }
                    }
                    onInteractionChanged?(false)
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.80)) {
                        isDragging = false
                        pressedZone = nil
                    }
                }
        )
    }

    private func zone(forX x: CGFloat) -> Zone {
        if x < trackPadding + sideWidth {
            return .minus
        } else if x > totalWidth - trackPadding - sideWidth {
            return .plus
        } else {
            return .fit
        }
    }

    @ViewBuilder
    private func zoneView<Content: View>(
        zone: Zone,
        width: CGFloat,
        height: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let title = zone == .fit ? fitTitle : zone == .minus ? "缩小" : "放大"
        let action: AppShortcutAction = zone == .fit ? .zoomFit : zone == .minus ? .zoomOut : .zoomIn
        let hint = title + shortcutStore.combo(for: action).hintSuffix
        let isHovered = !isDragging && hoverZone == zone
        let isPressed = !isDragging && pressedZone == zone
        let pressFill: Color = isPressed
            ? Color.primary.opacity(0.24)
            : Color.primary.opacity(isHovered ? 0.13 : 0)

        content()
            .foregroundStyle(Color.primary.opacity(isHovered || isPressed ? 1.0 : 0.88))
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .background(
                Capsule()
                    .fill(pressFill)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(zone == .fit ? "\(Int((currentDisplayScale * 100).rounded()))%" : "")
            .help(zone == .fit ? hint + "，左右拖动缩放" : hint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                switch zone {
                case .fit: onZoomFit()
                case .minus: onZoomOut()
                case .plus: onZoomIn()
                }
            }
            .scaleEffect(isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.10), value: isPressed)
    }
}
