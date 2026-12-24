import SwiftUI

struct LiquidGlassSegmentedControl<Option: Hashable & Identifiable, LabelContent: View>: View {
    let options: [Option]
    @Binding var selection: Option
    var previewWhileDragging = true
    @Environment(\.tracksInactivePanel) private var inactivePanel
    @ViewBuilder let label: (Option) -> LabelContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false
    @State private var dragThumbX: CGFloat = 0
    @State private var hoverIndex: Int?
    @GestureState private var pressedIndex: Int?

    private let trackPadding: CGFloat = 2

    var body: some View {
        GeometryReader { proxy in
            let count = max(1, options.count)
            let innerWidth = max(1, proxy.size.width - trackPadding * 2)
            let segmentWidth = innerWidth / CGFloat(count)
            let selectedIndex = options.firstIndex(of: selection) ?? 0
            let maxOffset = CGFloat(max(0, count - 1)) * segmentWidth
            let currentThumbX = isDragging ? dragThumbX : CGFloat(selectedIndex) * segmentWidth
            let activeIndex = min(
                count - 1,
                max(0, Int(((currentThumbX + segmentWidth / 2.0) / segmentWidth).rounded(.down)))
            )

            let trackFill = colorScheme == .dark
                ? Color.white.opacity(0.09)
                : Color.black.opacity(0.075)
            let trackStroke = Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackFill)
                    .overlay(
                        Capsule()
                            .strokeBorder(trackStroke, lineWidth: 0.5)
                    )
                    .zIndex(0)

                // Resting thumb is a crisp elevated pill behind text so borders & labels stay razor-sharp;
                // dragging lifts a crystal-clear Liquid Glass lens OVER the text for real optical refraction.
                if !isDragging || reduceMotion {
                    restingThumb(width: segmentWidth, height: max(18, proxy.size.height - trackPadding * 2))
                        .offset(x: trackPadding + currentThumbX)
                        .zIndex(1)
                }

                HStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                        let isActive = index == activeIndex
                        let isHovered = hoverIndex == index && !isActive
                        label(option)
                            .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                            .foregroundStyle(
                                isActive
                                    ? Color.primary
                                    : (isHovered ? Color.primary.opacity(0.92) : Color.primary.opacity(0.78))
                            )
                            .frame(width: segmentWidth, height: proxy.size.height)
                            .background {
                                Capsule().fill(Color.primary.opacity(
                                    pressedIndex == index && !isDragging ? 0.22 : isHovered ? 0.13 : 0))
                                    .padding(.vertical, trackPadding)
                            }
                            .contentShape(Rectangle())
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(isActive ? [.isSelected, .isButton] : .isButton)
                            .accessibilityAction { selection = option }
                            .background {
                                if inactivePanel {
                                    PanelHover(inside: Binding(
                                        get: { hoverIndex == index },
                                        set: { inside in hoverIndex = inside ? index : (hoverIndex == index ? nil : hoverIndex) }
                                    ))
                                }
                            }
                            .onHover { hovering in
                                guard !inactivePanel else { return }
                                hoverIndex = hovering ? index : (hoverIndex == index ? nil : hoverIndex)
                            }
                    }
                }
                .padding(.horizontal, trackPadding)
                .zIndex(2)

                if isDragging && !reduceMotion {
                    LiquidGlassDragLens(
                        width: segmentWidth,
                        height: max(18, proxy.size.height - trackPadding * 2),
                        glassScale: 1.14,
                        fallbackScale: 1.10,
                        shadowOpacity: 0.18,
                        shadowRadius: 8
                    )
                    .offset(x: trackPadding + currentThumbX)
                    .allowsHitTesting(false)
                    .zIndex(3)
                }
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($pressedIndex) { value, pressed, _ in
                        let x = value.location.x - trackPadding
                        pressed = min(count - 1, max(0, Int(x / segmentWidth)))
                    }
                    .onChanged { value in
                        let proposed = value.location.x - trackPadding - segmentWidth / 2.0
                        let clamped = min(maxOffset, max(0, proposed))
                        if !isDragging && abs(value.translation.width) >= 3 {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                                isDragging = true
                                dragThumbX = clamped
                            }
                        } else if isDragging {
                            dragThumbX = clamped
                        }

                        if isDragging && previewWhileDragging {
                            let previewIdx = min(
                                count - 1,
                                max(0, Int(((clamped + segmentWidth / 2.0) / segmentWidth).rounded(.down)))
                            )
                            if selection != options[previewIdx] {
                                selection = options[previewIdx]
                            }
                        }
                    }
                    .onEnded { value in
                        let targetIdx: Int
                        if abs(value.translation.width) < 3 {
                            let clickX = value.location.x - trackPadding
                            targetIdx = min(count - 1, max(0, Int((clickX / segmentWidth).rounded(.down))))
                        } else {
                            let proposed = value.location.x - trackPadding - segmentWidth / 2.0
                            let clamped = min(maxOffset, max(0, proposed))
                            targetIdx = min(
                                count - 1,
                                max(0, Int(((clamped + segmentWidth / 2.0) / segmentWidth).rounded(.down)))
                            )
                        }

                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            selection = options[targetIdx]
                            isDragging = false
                        }
                    }
            )
        }
        .frame(height: 32)
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    @ViewBuilder
    private func restingThumb(width: CGFloat, height: CGFloat) -> some View {
        let fillColor = colorScheme == .dark ? Color.white.opacity(0.22) : Color.white
        let strokeColor = colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.08)

        Capsule()
            .fill(fillColor)
            .frame(width: width, height: height)
            .overlay(
                Capsule()
                    .strokeBorder(strokeColor, lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.12), radius: 3, y: 1)
    }
}

struct LiquidGlassDragLens: View {
    let width: CGFloat
    let height: CGFloat
    let glassScale: CGFloat
    let fallbackScale: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat

    var body: some View {
        if #available(macOS 26.0, *) {
            Capsule()
                .fill(Color.clear)
                .frame(width: width, height: height)
                .glassEffect(.clear, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.65),
                                    Color.white.opacity(0.14)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1.0
                        )
                )
                .scaleEffect(glassScale)
                .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: 2)
        } else {
            Capsule()
                .fill(Color.white.opacity(0.22))
                .frame(width: width, height: height)
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.55), lineWidth: 1.0)
                )
                .scaleEffect(fallbackScale)
        }
    }
}

/// Only over the editor image. Keep text readable against white pages in dark
/// mode and dark photos in light mode. Panels and text results use regular glass.
private struct EditorGlass: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency, contrast == .standard {
            content
                .background(scheme == .dark ? Color.black.opacity(0.58) : Color.white.opacity(0.52), in: Capsule())
                .glassEffect(.clear, in: Capsule())
        } else {
            content.floatingGlassCapsule()
        }
    }
}

extension View {
    func editorGlassCapsule() -> some View { modifier(EditorGlass()) }

    @ViewBuilder
    private func floatingGlass<S: InsettableShape>(in shape: S) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.separator, lineWidth: 0.5).allowsHitTesting(false))
        }
    }

    func floatingGlassCapsule() -> some View {
        floatingGlass(in: Capsule())
    }

    func floatingGlassCircle() -> some View {
        floatingGlass(in: Circle())
    }

    func floatingGlassRoundedRect(cornerRadius: CGFloat = 18) -> some View {
        floatingGlass(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    @ViewBuilder
    func transparentWindowToolbar() -> some View {
        if #available(macOS 15.0, *) {
            self.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self.toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}
