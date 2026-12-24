import AppKit
import MosaicCore
import SwiftUI

/// The same controls in the capture panel and the editor. Only the selected
/// annotation tool owns a width. Off-preset values don't light up a false match.
struct InkLineControls: View {
    @Binding var pixels: Int
    @Binding var curved: Bool
    let tool: MosaicTool
    var compact = false
    var fixedEditorWidth = false
    private var side: CGFloat { compact ? 24 : 28 }
    private var separatorGap: CGFloat { compact ? 4 : 6 }

    // Switching tools must leave the colour swatches and zoom buttons in place.
    private var sampleExtra: CGFloat {
        guard fixedEditorWidth && tool == .pen else { return 0 }
        return (side * 2 + separatorGap * 2 + 1) / CGFloat(InkSettings.presets.count)
    }

    var body: some View {
        HStack(spacing: 0) {
            if tool == .arrow {
                ForEach([false, true], id: \.self) { bend in
                    let name = bend ? "弧形箭头" : "直箭头"
                    Button { curved = bend } label: {
                        ArrowSample(curved: bend)
                    }
                    .buttonStyle(ToolButtonStyle(selected: curved == bend, side: side))
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(curved == bend ? .isSelected : [])
                    .help("\(name) · 按住 Shift 临时切换")
                }
                ToolDivider().padding(.horizontal, separatorGap)
            }
            if tool.isAnnotation {
                ForEach(InkSettings.presets, id: \.self) { size in
                    Button { pixels = size } label: {
                        Capsule().fill(Color(nsColor: .labelColor))
                            .frame(width: (compact ? 14 : 16) + sampleExtra / 2, height: CGFloat(size))
                    }
                    .buttonStyle(ToolButtonStyle(selected: pixels == size, side: side, extraWidth: sampleExtra))
                    .accessibilityLabel("\(size) 像素")
                    .accessibilityAddTraits(pixels == size ? .isSelected : [])
                    .help("\(size) px")
                }
            } else {
                BrushSamples(tool: tool, pixels: $pixels, side: side)
            }
            Text("\(pixels) px")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(width: compact ? 42 : 48, height: 28)
                .overlay { WidthScrubber(pixels: $pixels, range: InkSettings.range(for: tool)) }
                .help("左右拖动或滚轮微调 · 1–\(InkSettings.range(for: tool).upperBound) px")
                .accessibilityLabel("\(tool.title)粗细")
                .accessibilityValue("\(pixels) 像素")
                .accessibilityAdjustableAction { direction in
                    pixels = InkSettings.clamp(pixels + (direction == .increment ? 1 : -1), range: InkSettings.range(for: tool))
                }
        }
        .fixedSize()
    }
}

struct BrushSamples: View {
    let tool: MosaicTool
    @Binding var pixels: Int
    let side: CGFloat
    var width: CGFloat? = nil

    var body: some View {
        let eraser = tool == .eraser
        let sizes = eraser ? InkSettings.eraserPresets : InkSettings.maskPresets
        let extra = width.map { max(0, $0 / CGFloat(sizes.count) - side) } ?? 0
        HStack(spacing: 0) {
            ForEach(sizes.indices, id: \.self) { index in
                let size = sizes[index]
                let d = CGFloat(4 + index * 3)
                Button { pixels = size } label: {
                    Circle()
                        .fill(Color(nsColor: .labelColor).opacity(eraser ? 0.12 : 0.92))
                        .overlay {
                            if eraser { Circle().strokeBorder(Color(nsColor: .labelColor), lineWidth: 1.3) }
                        }
                        .frame(width: d, height: d)
                }
                .buttonStyle(ToolButtonStyle(selected: size == pixels, side: side, extraWidth: extra))
                .accessibilityLabel("\(size) 像素")
                .accessibilityAddTraits(pixels == size ? .isSelected : [])
                .help("\(size) px")
            }
        }
    }
}

private struct ArrowSample: View {
    let curved: Bool

    var body: some View {
        Canvas { context, _ in
            let parts = MosaicRenderer.arrowPaths(from: CGPoint(x: 2, y: 14),
                to: CGPoint(x: 14, y: curved ? 4 : 2), width: 1.6,
                control: curved ? CGPoint(x: 1, y: 4) : nil)
            context.stroke(Path(parts.shaft), with: .color(Color(nsColor: .labelColor)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            context.fill(Path(parts.head), with: .color(Color(nsColor: .labelColor)))
        }
        .frame(width: 16, height: 16)
    }
}

/// Accumulate small trackpad motions; lifting a finger must stop changing the value.
struct InkWheel {
    private var residual: CGFloat = 0
    private var last: TimeInterval = 0

    mutating func step(_ event: NSEvent) -> Int {
        let delta = event.scrollingDeltaY
        guard event.momentumPhase.isEmpty, delta != 0, abs(delta) >= abs(event.scrollingDeltaX) else { return 0 }
        guard event.hasPreciseScrollingDeltas else { return delta > 0 ? 1 : -1 }
        if event.phase.contains(.began) || event.timestamp - last > 0.3 || delta * residual < 0 { residual = 0 }
        last = event.timestamp
        residual += delta
        let steps = Int(residual / 14)
        residual -= CGFloat(steps) * 14
        return min(3, max(-3, steps))
    }
}

private struct WidthScrubber: NSViewRepresentable {
    @Binding var pixels: Int

    let range: ClosedRange<Int>

    func makeNSView(context: Context) -> Scrubber { Scrubber(frame: .zero) }
    func updateNSView(_ view: Scrubber, context: Context) { view.value = $pixels; view.range = range }

    final class Scrubber: NSView {
        var value: Binding<Int>?
        var range = InkSettings.range
        private var startX: CGFloat = 0
        private var startValue = 0
        private var wheel = InkWheel()

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func mouseDown(with event: NSEvent) {
            startX = event.locationInWindow.x
            startValue = value?.wrappedValue ?? 1
        }
        override func mouseDragged(with event: NSEvent) {
            let steps = Int(((event.locationInWindow.x - startX) / 6).rounded())
            value?.wrappedValue = InkSettings.clamp(startValue + steps, range: range)
        }
        override func mouseUp(with event: NSEvent) {
            // Coalesced drag events can miss the final pointer location.
            mouseDragged(with: event)
        }
        override func scrollWheel(with event: NSEvent) {
            let steps = wheel.step(event)
            if let value, steps != 0 { value.wrappedValue = InkSettings.clamp(value.wrappedValue + steps, range: range) }
        }
    }
}

struct CaptureInkControls: View {
    let tool: MosaicTool
    var onStyleChange: (_ shape: Bool?) -> Void = { _ in }
    @Bindable var settings = InkSettings.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 0) {
            if tool == .mosaic {
                ForEach([MosaicEffectStyle.mosaic, .blur, .solid]) { style in
                    Button { settings.quickEffect = style } label: {
                        Image(systemName: style.systemImage)
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(ToolButtonStyle(selected: settings.quickEffect == style, side: 28))
                    .accessibilityLabel(style.shortTitle)
                    .accessibilityAddTraits(settings.quickEffect == style ? .isSelected : [])
                    .help(style == .solid ? "纯色遮挡 · 黑" : style.shortTitle)
                }
                ToolDivider().padding(.horizontal, 6)
            }
            InkLineControls(pixels: Binding(
                get: { settings.pixels(for: tool) },
                set: {
                    settings.setPixels($0, for: tool)
                    onStyleChange(nil)
                }
            ), curved: Binding(
                get: { settings.curved },
                set: {
                    settings.curved = $0
                    onStyleChange($0)
                }
            ), tool: tool)
        }
        .padding(.vertical, 5).padding(.horizontal, 7)
        .environment(\.tracksInactivePanel, true)
        .environment(\.controlActiveState, .active)
        .background {
            Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.34))
        }
        .floatingGlassCapsule()
        .fixedSize()
    }
}
