import CoreGraphics
import Foundation
import Observation

/// Output pixels, shared by the screenshot overlay and editor. The long-page
/// masking brush is the one screen-relative control in the editor.
@MainActor @Observable
public final class InkSettings {
    public static let shared = InkSettings()
    public nonisolated static let presets = [1, 2, 3, 5, 8]
    public nonisolated static let eraserPresets = [4, 8, 16, 32, 64]
    public nonisolated static let maskPresets = [8, 16, 32, 64, 96]
    public nonisolated static let range = 1...32
    public nonisolated static let brushRange = 1...120

    private let defaults: UserDefaults
    private let legacy: InkWidth?
    private var widths: [MosaicTool: Int] = [:]
    public var curved: Bool {
        didSet {
            if curved != oldValue { defaults.set(curved, forKey: "catHide.curvedArrow") }
        }
    }
    public var quickEffect: MosaicEffectStyle {
        didSet {
            if quickEffect != oldValue { defaults.set(quickEffect.rawValue, forKey: "catHide.quickEffect") }
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        legacy = defaults.string(forKey: "catHide.inkWidth").flatMap(InkWidth.init(rawValue:))
        curved = defaults.bool(forKey: "catHide.curvedArrow")
        quickEffect = defaults.string(forKey: "catHide.quickEffect").flatMap(MosaicEffectStyle.init(rawValue:)) ?? .blur
        for tool in MosaicTool.allCases where tool != .rectangle {
            let value = defaults.integer(forKey: "catHide.\(tool.rawValue)Pixels")
            if Self.range(for: tool).contains(value) { widths[tool] = value }
        }
    }

    public nonisolated static func range(for tool: MosaicTool) -> ClosedRange<Int> {
        tool.isAnnotation ? range : brushRange
    }

    public func pixels(for tool: MosaicTool, imageWidth: Int? = nil, height: Int? = nil) -> Int {
        if let selected = widths[tool] { return selected }
        if !tool.isAnnotation { return tool == .eraser ? 16 : 32 }
        // Keep an old relative editor preference until an explicit size is chosen.
        guard let legacy, let imageWidth, let height else { return tool == .arrow ? 2 : 3 }
        return Self.clamp(Int(legacy.pixels(forImageWidth: imageWidth, height: height)))
    }

    public nonisolated static func clamp(_ value: Int, range: ClosedRange<Int> = InkSettings.range) -> Int {
        min(range.upperBound, max(range.lowerBound, value))
    }

    public func setPixels(_ value: Int, for tool: MosaicTool) {
        let value = Self.clamp(value, range: Self.range(for: tool))
        guard tool != .rectangle, widths[tool] != value else { return }
        widths[tool] = value
        defaults.set(value, forKey: "catHide.\(tool.rawValue)Pixels")
    }
}

/// Two points encode a straight arrow. A third (middle) point is a quadratic
/// control point. This keeps undo, resizing and capture → editor lossless.
public struct ArrowGesture: Sendable {
    public let start: CGPoint
    public let curved: Bool
    private var last: CGPoint
    private var center: CGPoint
    private var distance: CGFloat = 0

    public init(start: CGPoint, curved: Bool) {
        self.start = start
        self.curved = curved
        last = start
        center = start
    }

    /// Weight by distance instead of mouse sample count so slow movements and
    /// high polling rates don't pull the bend toward one end. Memory stays O(1).
    public mutating func points(to tip: CGPoint, inside bounds: CGRect) -> [CGPoint] {
        guard curved else { return [start, tip] }
        let step = hypot(tip.x - last.x, tip.y - last.y)
        if step > 0 {
            distance += step
            center.x += ((last.x + tip.x) / 2 - center.x) * (step / distance)
            center.y += ((last.y + tip.y) / 2 - center.y) * (step / distance)
            last = tip
        }
        let dx = tip.x - start.x, dy = tip.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return [start, tip] }
        let nx = -dy / length, ny = dx / length
        let deviation = nx * (center.x - start.x) + ny * (center.y - start.y)
        // A straight drag or two clicks still gives a gentle, tail-biased curve.
        // Ease into a hand-drawn bend instead of jumping to the other side
        // when tiny pointer movements cross the automatic-curve threshold.
        let t = min(1, max(0, (abs(deviation) / length - 0.015) / 0.055))
        let automatic = 0.26 * length
        let manual = min(length * 0.75, max(-length * 0.75, 3 * deviation))
        let bend = automatic + (manual - automatic) * t * t * (3 - 2 * t)
        func control(_ offset: CGFloat) -> CGPoint {
            CGPoint(x: min(bounds.maxX, max(bounds.minX, start.x + dx * 0.35 + nx * offset)),
                    y: min(bounds.maxY, max(bounds.minY, start.y + dy * 0.35 + ny * offset)))
        }
        var c = control(bend)
        if abs((c.x - start.x) * nx + (c.y - start.y) * ny) < abs(bend) * 0.25 {
            c = control(-bend)
        }
        return [start, c, tip]
    }
}
