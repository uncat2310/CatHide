import AppKit
import MosaicCore
import SwiftUI

/// The scroll document only supplies coordinates. The bitmap and interactive
/// overlay have separate, viewport-sized backing stores even on a 100k-row page.
struct LongPreview: NSViewRepresentable {
    let image: CGImage
    let trim: Trim
    let cutting: Bool
    @Binding var zoom: CGFloat
    let commit: (Trim) -> Void

    func makeNSView(context: Context) -> LongScrollView { LongScrollView(self) }
    func updateNSView(_ view: LongScrollView, context: Context) { view.update(self) }
}

private final class FlippedPage: NSView {
    override var isFlipped: Bool { true }
}

final class LongScrollView: NSScrollView {
    private let page = FlippedPage()
    private let bitmap = PageBitmap()
    private let controls = TrimControls()
    private(set) var model: LongPreview
    private(set) var factor: CGFloat = 1
    private(set) var origin: CGPoint = .zero
    private(set) var bands: [Range<Int>]
    private var fitWidth: Int
    private var displayedZoom: CGFloat = 1
    private var viewport: CGSize = .zero
    private let inset: CGFloat = 20

    init(_ model: LongPreview) {
        self.model = model
        bands = model.trim.bands
        fitWidth = model.trim.right - model.trim.left
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        documentView = page
        bitmap.owner = self
        controls.owner = self
        page.addSubview(bitmap)
        page.addSubview(controls)
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(reposition),
            name: NSView.boundsDidChangeNotification, object: contentView)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ next: LongPreview) {
        let changed = model.trim != next.trim || model.image !== next.image
        let resized = next.zoom != displayedZoom
        if changed || resized || model.cutting != next.cutting { controls.cancel() }
        model = next
        if changed { bands = next.trim.bands }
        if changed || resized { fit(anchor: zoomAnchor); zoomAnchor = nil }
        controls.needsDisplay = true
        window?.invalidateCursorRects(for: controls)
    }

    override func layout() {
        super.layout()
        if viewport != contentSize, contentSize.width > 48 {
            controls.cancel()
            fit(anchor: nil)
        }
    }

    private var zoomAnchor: CGPoint?
    private func fit(anchor: CGPoint?) {
        viewport = contentSize
        displayedZoom = model.zoom
        let old = contentView.bounds.origin
        let point = anchor ?? .zero
        let row = (old.y + point.y - origin.y) / factor
        let col = (old.x + point.x - origin.x) / factor
        let first = page.frame.isEmpty
        let oldScale = factor
        // Restoring a detected sidebar can make the page wider than the
        // initially selected columns. Keep both handles reachable at fit.
        fitWidth = max(fitWidth, model.trim.right - model.trim.left)
        factor = max(1, viewport.width - 2 * inset) / CGFloat(fitWidth) * model.zoom
        let w = CGFloat(model.image.width) * factor
        let h = CGFloat(model.trim.height) * factor
        origin = CGPoint(x: max(inset, (viewport.width - w) / 2), y: inset)
        page.setFrameSize(CGSize(width: w + 2 * origin.x, height: max(viewport.height, h + 2 * inset)))
        let left = CGFloat(model.trim.left) * factor
        let x: CGFloat
        if first {
            x = left
        } else if model.zoom == 1 {
            // Trimming needn't recenter the page while the user adjusts an edge.
            x = min(left, max(CGFloat(model.trim.right - fitWidth) * factor, old.x))
        } else {
            x = anchor == nil ? old.x : origin.x + col * factor - point.x
        }
        let y = first || (old.y == 0 && anchor == nil) ? 0 :
            (oldScale == factor ? old.y : origin.y + row * factor - point.y)
        move(to: CGPoint(x: x, y: y))
        reposition()
    }

    func move(to point: CGPoint) {
        var rect = contentView.bounds
        rect.origin = point
        contentView.scroll(to: contentView.constrainBoundsRect(rect).origin)
        reflectScrolledClipView(contentView)
    }

    @objc private func reposition() {
        let visible = contentView.bounds
        bitmap.frame = visible
        controls.frame = visible
        bitmap.needsDisplay = true
        controls.needsDisplay = true
        controls.placeSeams()
        window?.invalidateCursorRects(for: controls)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if controls.isDragging && event.keyCode == 53 {
            controls.cancel()
            return true
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !controls.isDragging else { return super.performKeyEquivalent(with: event) }
        let bounds = contentView.bounds
        let step = max(1, bounds.height - 24)
        let y: CGFloat
        switch event.keyCode {
        case 115: y = 0
        case 119: y = page.frame.height - bounds.height
        case 116: y = bounds.minY - step
        case 121: y = bounds.minY + step
        default: return super.performKeyEquivalent(with: event)
        }
        move(to: CGPoint(x: bounds.minX, y: y))
        return true
    }

    private func magnify(_ value: CGFloat, event: NSEvent) {
        guard !controls.isDragging else { return }
        zoomAnchor = controls.convert(event.locationInWindow, from: nil)
        let next = min(3, max(0.25, value))
        if next != model.zoom { model.zoom = next } else { zoomAnchor = nil }
    }
    override func magnify(with event: NSEvent) {
        magnify(model.zoom * exp(event.magnification), event: event)
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            magnify(model.zoom * exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.005 : 0.08)), event: event)
        } else {
            super.scrollWheel(with: event)
            controls.refreshDrag()
        }
    }
}

private final class PageBitmap: NSView {
    weak var owner: LongScrollView?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let owner, let context = NSGraphicsContext.current?.cgContext else { return }
        let image = owner.model.image, k = owner.factor
        let x = owner.origin.x - frame.minX
        var y = owner.origin.y - frame.minY
        context.interpolationQuality = .medium
        for band in owner.bands {
            let end = y + CGFloat(band.count) * k
            defer { y = end }
            if y >= bounds.maxY { break }
            if end <= 0 { continue }
            let lo = max(0, Int(floor(-y / k)))
            let hi = min(band.count, Int(ceil((bounds.maxY - y) / k)))
            guard hi > lo, let strip = image.cropping(to: CGRect(x: 0, y: band.lowerBound + lo,
                                                                  width: image.width, height: hi - lo)) else { continue }
            context.saveGState()
            context.translateBy(x: x, y: y + CGFloat(hi) * k)
            context.scaleBy(x: k, y: -k)
            context.draw(strip, in: CGRect(x: 0, y: 0, width: image.width, height: hi - lo))
            context.restoreGState()
        }
    }
}

/// Auto-scroll is time-driven, so a stationary pointer can keep extending a
/// selection. Horizontal edge trims must never move the page vertically.
@MainActor
final class CropScroller {
    private var task: Task<Void, Never>?
    func stop() { task?.cancel(); task = nil }
    private var speed: CGFloat = 0
    func follow(y: CGFloat, range: ClosedRange<CGFloat>, scroll: @escaping @MainActor (CGFloat) -> Void) {
        let distance = y - min(range.upperBound, max(range.lowerBound, y))
        speed = min(24, max(-24, distance * 0.5))
        guard distance != 0 else { stop(); return }
        if task != nil { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                scroll(self.speed)
            }
        }
    }
    deinit { task?.cancel() }
}

final class TrimControls: NSView {
    weak var owner: LongScrollView?
    private var seams: [NSButton] = []
    private struct Drag {
        let start: CGPoint
        let edge: Trim.Edge?
        var point: CGPoint
    }
    private var drag: Drag?
    private let scroller = CropScroller()
    var isDragging: Bool { drag != nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var imageOrigin: CGPoint {
        guard let owner else { return .zero }
        return CGPoint(x: owner.origin.x - frame.minX, y: owner.origin.y - frame.minY)
    }
    private var box: CGRect {
        guard let owner else { return .zero }
        let t = owner.model.trim, k = owner.factor
        return CGRect(x: imageOrigin.x + CGFloat(t.left) * k, y: imageOrigin.y,
                      width: CGFloat(t.right - t.left) * k, height: CGFloat(t.height) * k)
    }

    func placeSeams() {
        guard let owner else { return }
        var row = 0, used = 0
        let r = box.intersection(bounds)
        if !r.isNull, r.width > 46 {
            for band in owner.bands.dropLast() {
                row += band.count
                let y = imageOrigin.y + CGFloat(row) * owner.factor
                if y < -14 || y > bounds.maxY + 14 { continue }
                if used == seams.count {
                    let button = NSButton(image: NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "恢复此段")!,
                                          target: self, action: #selector(restore(_:)))
                    button.bezelStyle = .circular
                    button.bezelColor = .controlAccentColor
                    button.contentTintColor = .white
                    button.isBordered = true
                    button.toolTip = "恢复此段"
                    button.setAccessibilityLabel("恢复此段")
                    addSubview(button)
                    seams.append(button)
                }
                let button = seams[used]
                button.tag = band.upperBound
                button.frame = CGRect(x: r.maxX - 44, y: y - 13, width: 28, height: 26)
                button.isHidden = false
                used += 1
            }
        }
        for button in seams.dropFirst(used) { button.isHidden = true }
    }

    @objc private func restore(_ sender: NSButton) {
        guard let owner, let result = owner.model.trim.restoringSeam(after: sender.tag) else { return }
        owner.model.commit(result)
    }

    private func hit(_ edge: Trim.Edge) -> CGRect {
        let r = box
        switch edge {
        case .top, .bottom:
            return CGRect(x: r.minX, y: (edge == .top ? r.minY : r.maxY) - 11,
                          width: r.width, height: 22)
        case .left, .right:
            return CGRect(x: (edge == .left ? r.minX : r.maxX) - 11, y: r.minY,
                          width: 22, height: r.height)
        }
    }

    override func resetCursorRects() {
        if owner?.model.cutting == true { addCursorRect(visibleRect, cursor: .crosshair) }
        for edge in Trim.Edge.allCases {
            let rect = hit(edge).intersection(visibleRect)
            if !rect.isNull { addCursorRect(rect, cursor: edge == .left || edge == .right ? .resizeLeftRight : .resizeUpDown) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        var r = box
        let full = CGRect(x: imageOrigin.x, y: r.minY, width: CGFloat(owner.model.image.width) * owner.factor, height: r.height)
        if let drag {
            let start = drag.start.y - frame.minY
            let dy = drag.point.y - start, dx = drag.point.x - (drag.start.x - frame.minX)
            let minW = min(24 * owner.factor, r.width), minH = min(24 * owner.factor, r.height)
            switch drag.edge {
            case .top:
                let end = r.maxY
                r.origin.y = min(end - minH, max(r.minY, r.minY + dy))
                r.size.height = end - r.minY
            case .bottom: r.size.height = min(r.height, max(minH, r.height + dy))
            case .left:
                let end = r.maxX
                r.origin.x = max(full.minX, min(end - minW, r.minX + dx))
                r.size.width = end - r.minX
            case .right: r.size.width = max(minW, min(full.maxX - r.minX, r.width + dx))
            case nil:
                let mark = CGRect(x: r.minX, y: min(start, drag.point.y), width: r.width, height: abs(dy)).intersection(r)
                if !mark.isNull {
                    NSColor.systemRed.withAlphaComponent(0.27).setFill()
                    mark.fill()
                    NSColor.systemRed.setStroke()
                    NSBezierPath(rect: mark).stroke()
                }
            }
        }
        let shade = NSBezierPath(rect: full)
        shade.appendRect(r)
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        shade.fill()
        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: r)
        border.lineWidth = 1.5
        border.stroke()
        var y = full.minY
        for band in owner.bands.dropLast() {
            y += CGFloat(band.count) * owner.factor
            if r.minY < y, y < r.maxY {
                NSBezierPath.strokeLine(from: CGPoint(x: r.minX, y: y), to: CGPoint(x: r.maxX, y: y))
            }
        }
        let visible = r.intersection(bounds)
        guard !visible.isNull else { return }
        func grip(_ frame: CGRect) {
            let path = NSBezierPath(roundedRect: frame, xRadius: 2.5, yRadius: 2.5)
            NSColor.white.setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.47).setStroke()
            path.stroke()
        }
        let w = min(40, visible.width * 0.6), h = min(40, visible.height * 0.6)
        for x in [r.minX, r.maxX] { grip(CGRect(x: x - 2.5, y: visible.midY - h / 2, width: 5, height: h)) }
        for y in [r.minY, r.maxY] { grip(CGRect(x: visible.midX - w / 2, y: y - 2.5, width: w, height: 5)) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        // The entire side is live, including when the cut tool is selected.
        let edge = [p.x < box.midX ? Trim.Edge.left : .right, p.y < box.midY ? .top : .bottom]
            .first { hit($0).contains(p) }
        guard edge != nil || (owner.model.cutting && box.contains(p)) else { return }
        window?.makeFirstResponder(self)
        drag = Drag(start: convert(p, to: superview), edge: edge, point: p)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let d = drag else { return }
        let p = convert(event.locationInWindow, from: nil)
        drag?.point = p
        needsDisplay = true
        guard d.edge != .left, d.edge != .right, bounds.height > 40 else { return }
        scroller.follow(y: p.y, range: 16...(bounds.height - 16)) { [weak self] delta in
            guard let self, let owner, self.isDragging else { return }
            owner.move(to: CGPoint(x: frame.minX, y: frame.minY + delta))
        }
    }

    func refreshDrag() { if isDragging { needsDisplay = true } }

    override func mouseUp(with event: NSEvent) {
        defer { cancel() }
        guard let d = drag, let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        let end = convert(p, to: superview)
        let t = owner.model.trim, k = owner.factor
        if let edge = d.edge {
            let delta = edge == .left || edge == .right ? end.x - d.start.x : end.y - d.start.y
            guard abs(delta) >= 1 else { return }
            owner.model.commit(t.trimming(edge, by: Int((delta / k).rounded()),
                                          width: owner.model.image.width, height: owner.model.image.height))
        } else if abs(end.y - d.start.y) >= 3 {
            let a = Int(((d.start.y - owner.origin.y) / k).rounded())
            let b = Int(((end.y - owner.origin.y) / k).rounded())
            owner.model.commit(t.removingRows(min(a, b)..<max(a, b)))
        }
    }

    func cancel() {
        scroller.stop()
        drag = nil
        needsDisplay = true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(resigned),
                name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }
    @objc private func resigned() { cancel() }
    override func cancelOperation(_ sender: Any?) {
        if isDragging { cancel() } else { super.cancelOperation(sender) }
    }
}
