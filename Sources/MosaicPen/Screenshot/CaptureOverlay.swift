import AppKit
import QuartzCore

/// What the user chose for the selected area.
enum CaptureAction {
    case copy
    case save
    case edit
}

/// Snipaste-style capture: every display is frozen, the user drags a region (or clicks a window),
/// then copies, saves or sends it to the editor. All frozen images are dropped when it closes.
@MainActor
final class CaptureSession {
    /// `marks` are filled only for .edit: then `image` is the clean capture and the marks
    /// travel separately so the editor can still change them.
    typealias Finish = (_ image: CGImage?, _ marks: [CapturePixelMark], _ scale: CGFloat, _ action: CaptureAction?) -> Void

    private var panels: [CapturePanel] = []
    private var views: [CaptureOverlayView] = []
    private let finish: Finish
    private var done = false

    init(screens: [FrozenScreen], finish: @escaping Finish) {
        self.finish = finish
        for frozen in screens {
            let panel = CapturePanel(screen: frozen.screen)
            let view = CaptureOverlayView(frozen: frozen, session: self)
            view.frame = NSRect(origin: .zero, size: frozen.screen.frame.size)
            panel.contentView = view
            panels.append(panel)
            views.append(view)
        }
    }

    /// The panels take keys without activating the app, so the app you were in stays in front
    /// and ⌘V works there right after copying.
    func show() {
        let mouse = NSEvent.mouseLocation
        // Lay out the first frame before anything is on screen: the window under the pointer
        // is already highlighted, so nothing jumps when the mouse first moves.
        for (panel, view) in zip(panels, views) {
            view.prime(pointerInScreen: mouse, isActiveScreen: panel.frame.contains(mouse))
            panel.displayIfNeeded()
        }
        CATransaction.flush()
        for panel in panels {
            panel.orderFrontRegardless()
        }
        let start = panels.first { $0.frame.contains(mouse) } ?? panels.first
        start?.makeKey()
        if let view = start?.contentView as? CaptureOverlayView {
            start?.makeFirstResponder(view)
        }
        NSCursor.crosshair.set()
    }

    /// One screen started a selection: the others drop their window highlight.
    func didBeginSelection(on view: CaptureOverlayView) {
        for other in views where other !== view {
            other.clearSelection()
        }
    }

    func focus(_ view: CaptureOverlayView) {
        guard let window = view.window, !window.isKeyWindow else { return }
        window.makeKey()
        window.makeFirstResponder(view)
    }

    /// Pressing the shortcut again while selecting cancels.
    func cancel() {
        complete(image: nil, marks: [], scale: 1, action: nil)
    }

    func complete(image: CGImage?, marks: [CapturePixelMark] = [], scale: CGFloat, action: CaptureAction?) {
        guard !done else { return }
        done = true
        for view in views {
            view.releaseImages()
        }
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
        views.removeAll()
        NSCursor.arrow.set()
        finish(image, marks, scale, action)
    }
}

final class CapturePanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        // No zoom-in animation: the frozen screen must sit exactly on the real one.
        animationBehavior = .none
        level = .screenSaver
        // Transparent: should a frame ever show before the frozen picture is drawn, what is
        // behind is the live screen, which looks the same. An opaque panel would flash black.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Quick marks made right in the capture window, before copying.
enum CaptureTool: CaseIterable {
    case pen
    case arrow
    case mosaic
    /// Removes whole marks it touches.
    case eraser
}

/// One mark, in the overlay's coordinates (points, bottom-left origin).
enum CaptureMark {
    case pen([NSPoint])
    case arrow(from: NSPoint, to: NSPoint)
    case mosaic([NSPoint])
}

/// A mark handed to the editor, in the captured image's pixels (bottom-left origin), so it stays
/// editable there and 对比原图 shows the clean capture.
struct CapturePixelMark {
    enum Kind { case pen, arrow, mosaic }
    let kind: Kind
    let points: [CGPoint]
    /// Line width (or mosaic brush width) in pixels.
    let width: CGFloat
}

enum CaptureInk {
    static let color = NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
    static let penWidth: CGFloat = 3
    static let arrowWidth: CGFloat = 3
    static let mosaicWidth: CGFloat = 30
    static let mosaicBlock: CGFloat = 8
    static let eraserRadius: CGFloat = 8

    static func distance(_ p: NSPoint, toSegment a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Whether the eraser at `p` touches the mark.
    static func hits(_ mark: CaptureMark, at p: NSPoint) -> Bool {
        func nearLine(_ pts: [NSPoint], _ halfWidth: CGFloat) -> Bool {
            let reach = eraserRadius + halfWidth
            guard let first = pts.first else { return false }
            if pts.count == 1 { return hypot(p.x - first.x, p.y - first.y) <= reach }
            return zip(pts, pts.dropFirst()).contains { distance(p, toSegment: $0, $1) <= reach }
        }
        switch mark {
        case .pen(let pts): return nearLine(pts, penWidth / 2)
        case .mosaic(let pts): return nearLine(pts, mosaicWidth / 2)
        case .arrow(let a, let b): return nearLine([a, b], arrowWidth * 2)
        }
    }

    static func polyline(_ points: [NSPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: first) // a click leaves a dot
        } else {
            for p in points.dropFirst() { path.addLine(to: p) }
        }
        return path
    }

    /// Shaft (to stroke) and head (to fill) of an arrow.
    static func arrowParts(from a: NSPoint, to b: NSPoint, width: CGFloat = arrowWidth) -> (shaft: CGPath, head: CGPath) {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = max(0.001, hypot(dx, dy))
        let ux = dx / length, uy = dy / length
        let headLength = min(length, max(12, width * 5))
        let headHalf = headLength * 0.5
        let base = NSPoint(x: b.x - ux * headLength * 0.85, y: b.y - uy * headLength * 0.85)
        let shaft = CGMutablePath()
        shaft.move(to: a)
        shaft.addLine(to: base)
        let back = NSPoint(x: b.x - ux * headLength, y: b.y - uy * headLength)
        let head = CGMutablePath()
        head.move(to: b)
        head.addLine(to: NSPoint(x: back.x - uy * headHalf, y: back.y + ux * headHalf))
        head.addLine(to: base)
        head.addLine(to: NSPoint(x: back.x + uy * headHalf, y: back.y - ux * headHalf))
        head.closeSubpath()
        return (shaft, head)
    }

    /// Mosaic by drawing the screen tiny and scaling it back up without smoothing. Plain
    /// CoreGraphics on the CPU: no Core Image / GPU context, and the small copy is only a few KB.
    static func pixellate(_ image: CGImage, block: CGFloat) -> CGImage? {
        let block = max(2, block)
        let w = max(1, Int((CGFloat(image.width) / block).rounded(.up)))
        let h = max(1, Int((CGFloat(image.height) / block).rounded(.up)))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Drawn back over the full screen with interpolation off, each pixel becomes a block.
        return ctx.makeImage()
    }
}

@MainActor
final class CaptureOverlayView: NSView {
    private enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum Drag {
        case none
        /// Mouse is down but has not moved far enough to count as a drag.
        case pending(start: NSPoint)
        case selecting(start: NSPoint)
        case moving(offset: NSPoint)
        case resizing(Handle, original: NSRect)
        /// Drawing a pen or mosaic line.
        case drawing
        /// Dragging out an arrow, or (if the mouse barely moves) the first of two clicks.
        case arrowing(start: NSPoint)
        /// Wiping marks away.
        case erasing
    }

    private let frozen: FrozenScreen
    private weak var session: CaptureSession?

    private var hoverRect: NSRect?
    private var selection: NSRect?
    private var drag: Drag = .none

    private var tool: CaptureTool?
    private var marks: [CaptureMark] = []
    /// Earlier states of `marks`, for 撤销 (also brings back what the eraser removed).
    private var history: [[CaptureMark]] = []
    /// The eraser removed something in the current drag.
    private var erasedInDrag = false
    private var lastEraserPoint: NSPoint?
    /// The line being drawn right now.
    private var liveMark: CaptureMark?
    /// Arrow by clicks: first point set, waiting for the second.
    private var arrowStart: NSPoint?
    /// Arrow by clicks: both points set, waiting for a right click (or any other action) to confirm.
    private var pendingArrow: (NSPoint, NSPoint)?
    private var pointer: NSPoint?
    private var mosaicImageStorage: CGImage?
    private var mosaicImage: CGImage? {
        if mosaicImageStorage == nil {
            mosaicImageStorage = CaptureInk.pixellate(frozen.image, block: CaptureInk.mosaicBlock * frozen.scale)
        }
        return mosaicImageStorage
    }

    /// Holds the layers; added first so the label and toolbar stay above it.
    private let canvas = PassthroughView()
    private let imageLayer = CALayer()
    private let marksLayer = CALayer()
    private let marksClip = CAShapeLayer()
    private let mosaicLayer = CALayer()
    private let mosaicMask = CAShapeLayer()
    private let inkLayer = CAShapeLayer()
    private let headLayer = CAShapeLayer()
    private let previewInk = CAShapeLayer()
    private let previewHead = CAShapeLayer()
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let sizeLabel = CaptureSizeLabel()
    private lazy var toolbar = CaptureToolbar { [weak self] item in self?.toolbarTapped(item) }

    init(frozen: FrozenScreen, session: CaptureSession) {
        self.frozen = frozen
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true

        imageLayer.contents = frozen.image
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest

        mosaicLayer.contentsGravity = .resize
        mosaicLayer.magnificationFilter = .nearest
        mosaicMask.fillColor = nil
        mosaicMask.strokeColor = NSColor.black.cgColor
        mosaicMask.lineWidth = CaptureInk.mosaicWidth
        mosaicMask.lineCap = .round
        mosaicMask.lineJoin = .round
        mosaicLayer.mask = mosaicMask

        for ink in [inkLayer, previewInk] {
            ink.fillColor = nil
            ink.strokeColor = CaptureInk.color.cgColor
            ink.lineWidth = CaptureInk.penWidth
            ink.lineCap = .round
            ink.lineJoin = .round
        }
        for head in [headLayer, previewHead] {
            head.fillColor = CaptureInk.color.cgColor
            head.lineJoin = .round
        }
        previewInk.opacity = 0.7
        previewHead.opacity = 0.7

        marksClip.fillColor = NSColor.black.cgColor
        marksLayer.mask = marksClip
        for sub in [mosaicLayer, inkLayer, headLayer, previewInk, previewHead] {
            marksLayer.addSublayer(sub)
        }

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.42).cgColor
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.controlAccentColor.cgColor
        borderLayer.lineWidth = 1.5
        handleLayer.fillColor = NSColor.white.cgColor
        handleLayer.strokeColor = NSColor.controlAccentColor.cgColor
        handleLayer.lineWidth = 1.2
        canvas.wantsLayer = true
        for sub in [imageLayer, marksLayer, dimLayer, borderLayer, handleLayer] {
            canvas.layer?.addSublayer(sub)
        }
        addSubview(canvas)
        addSubview(sizeLabel)
        addSubview(toolbar)
        sizeLabel.isHidden = true
        toolbar.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        canvas.frame = bounds
        withoutAnimation {
            for l in [imageLayer, marksLayer, mosaicLayer, mosaicMask, inkLayer, headLayer, previewInk, previewHead, marksClip] {
                l.frame = bounds
            }
        }
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self
        ))
    }

    /// Drops the frozen screen from the layers right away instead of waiting for the view to go.
    func releaseImages() {
        // Tracking areas keep their owner alive; without this the view (and the whole frozen
        // screen it holds) would never be freed.
        trackingAreas.forEach(removeTrackingArea)
        toolbar.removeTrackingAreas()
        withoutAnimation {
            imageLayer.contents = nil
            mosaicLayer.contents = nil
        }
        mosaicImageStorage = nil
    }

    /// Sets the first frame's highlight from where the pointer is when the shortcut fires.
    func prime(pointerInScreen mouse: NSPoint, isActiveScreen: Bool) {
        if isActiveScreen {
            let local = NSPoint(x: mouse.x - frozen.screen.frame.minX, y: mouse.y - frozen.screen.frame.minY)
            pointer = local
            hoverRect = snapRect(at: local)
        }
        refresh()
    }

    func clearSelection() {
        selection = nil
        hoverRect = nil
        drag = .none
        resetMarks()
        refresh()
    }

    private func addMark(_ mark: CaptureMark) {
        history.append(marks)
        marks.append(mark)
    }

    private func resetMarks() {
        history.removeAll()
        marks.removeAll()
        liveMark = nil
        arrowStart = nil
        pendingArrow = nil
        tool = nil
        redrawMarks()
    }

    // MARK: - Geometry

    /// The topmost window under the point, or the whole screen.
    private func snapRect(at point: NSPoint) -> NSRect {
        frozen.windows.first { $0.contains(point) } ?? bounds
    }

    private func handleRects(for rect: NSRect) -> [(Handle, NSRect)] {
        let s: CGFloat = 8
        func box(_ x: CGFloat, _ y: CGFloat) -> NSRect { NSRect(x: x - s / 2, y: y - s / 2, width: s, height: s) }
        return [
            (.topLeft, box(rect.minX, rect.maxY)),
            (.top, box(rect.midX, rect.maxY)),
            (.topRight, box(rect.maxX, rect.maxY)),
            (.right, box(rect.maxX, rect.midY)),
            (.bottomRight, box(rect.maxX, rect.minY)),
            (.bottom, box(rect.midX, rect.minY)),
            (.bottomLeft, box(rect.minX, rect.minY)),
            (.left, box(rect.minX, rect.midY)),
        ]
    }

    private func handle(at point: NSPoint) -> Handle? {
        guard let selection else { return nil }
        return handleRects(for: selection).first { $0.1.insetBy(dx: -5, dy: -5).contains(point) }?.0
    }

    private func clamp(_ p: NSPoint, to r: NSRect? = nil) -> NSPoint {
        let r = r ?? bounds
        return NSPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    private static func rect(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// Selections snap to whole pixels so the copied size matches the label.
    private func pixelAligned(_ r: NSRect) -> NSRect {
        let s = frozen.scale
        let x0 = (r.minX * s).rounded() / s, y0 = (r.minY * s).rounded() / s
        let x1 = (r.maxX * s).rounded() / s, y1 = (r.maxY * s).rounded() / s
        return NSRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    // MARK: - Drawing

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func redrawMarks() {
        var all = marks
        if let liveMark { all.append(liveMark) }
        let mosaicPath = CGMutablePath()
        let ink = CGMutablePath()
        let heads = CGMutablePath()
        for mark in all {
            switch mark {
            case .mosaic(let pts): mosaicPath.addPath(CaptureInk.polyline(pts))
            case .pen(let pts): ink.addPath(CaptureInk.polyline(pts))
            case .arrow(let a, let b):
                let parts = CaptureInk.arrowParts(from: a, to: b)
                ink.addPath(parts.shaft)
                heads.addPath(parts.head)
            }
        }
        // Arrow being placed by clicks: a dot at the start, then a faint preview to the pointer.
        let previewLine = CGMutablePath()
        let previewHeads = CGMutablePath()
        if let (a, b) = pendingArrow {
            let parts = CaptureInk.arrowParts(from: a, to: b)
            previewLine.addPath(parts.shaft)
            previewHeads.addPath(parts.head)
        } else if let a = arrowStart {
            previewHeads.addEllipse(in: NSRect(x: a.x - 3, y: a.y - 3, width: 6, height: 6))
            if let p = pointer, hypot(p.x - a.x, p.y - a.y) > 4 {
                let parts = CaptureInk.arrowParts(from: a, to: p)
                previewLine.addPath(parts.shaft)
                previewHeads.addPath(parts.head)
            }
        }
        withoutAnimation {
            if !mosaicPath.isEmpty, mosaicLayer.contents == nil {
                mosaicLayer.contents = mosaicImage
            }
            mosaicMask.path = mosaicPath
            inkLayer.path = ink
            headLayer.path = heads
            previewInk.path = previewLine
            previewHead.path = previewHeads
            marksClip.path = selection.map { CGPath(rect: $0, transform: nil) }
        }
        toolbar.canUndo = !history.isEmpty || pendingArrow != nil || arrowStart != nil
    }

    private func refresh() {
        let shown = selection ?? hoverRect
        withoutAnimation {
            let dim = CGMutablePath()
            dim.addRect(bounds)
            if let shown { dim.addRect(shown) }
            dimLayer.frame = bounds
            dimLayer.path = dim
            borderLayer.frame = bounds
            borderLayer.path = shown.map { CGPath(rect: $0.insetBy(dx: -0.75, dy: -0.75), transform: nil) }
            handleLayer.frame = bounds
            if let selection, !isDraggingNewSelection, !isMarking {
                let path = CGMutablePath()
                for (_, r) in handleRects(for: selection) {
                    path.addEllipse(in: r)
                }
                handleLayer.path = path
            } else {
                handleLayer.path = nil
            }
            marksClip.path = selection.map { CGPath(rect: $0, transform: nil) }
        }

        if let shown {
            let px = pixelSize(of: shown)
            sizeLabel.text = "\(px.width) × \(px.height)"
            sizeLabel.sizeToFit()
            var origin = NSPoint(x: shown.minX, y: shown.maxY + 6)
            if origin.y + sizeLabel.frame.height > bounds.maxY {
                origin.y = shown.maxY - sizeLabel.frame.height - 6
                origin.x += 6
            }
            origin.x = min(max(origin.x, bounds.minX + 4), bounds.maxX - sizeLabel.frame.width - 4)
            sizeLabel.setFrameOrigin(origin)
            sizeLabel.isHidden = false
        } else {
            sizeLabel.isHidden = true
        }

        if let selection, !isDraggingAnything {
            toolbar.selectedTool = tool
            let size = toolbar.frame.size
            var origin = NSPoint(x: selection.maxX - size.width, y: selection.minY - size.height - 8)
            if origin.y < bounds.minY + 4 {
                origin.y = selection.maxY + 8
                if origin.y + size.height > bounds.maxY - 4 {
                    origin.y = selection.minY + 8
                    origin.x -= 8
                }
            }
            origin.x = min(max(origin.x, bounds.minX + 4), bounds.maxX - size.width - 4)
            toolbar.setFrameOrigin(origin)
            toolbar.isHidden = false
        } else {
            toolbar.isHidden = true
        }

        // Toolbar moved above the selection: the size goes inside its top-left corner instead.
        if let shown, !toolbar.isHidden, !sizeLabel.isHidden, toolbar.frame.insetBy(dx: -2, dy: -2).intersects(sizeLabel.frame) {
            sizeLabel.setFrameOrigin(NSPoint(x: shown.minX + 6, y: shown.maxY - sizeLabel.frame.height - 6))
        }
    }

    private var isDraggingNewSelection: Bool {
        if case .selecting = drag { return true }
        return false
    }

    private var isMarking: Bool {
        switch drag {
        case .drawing, .arrowing, .erasing: true
        default: false
        }
    }

    private var isDraggingAnything: Bool {
        switch drag {
        case .none, .pending: false
        default: true
        }
    }

    private func pixelSize(of rect: NSRect) -> (width: Int, height: Int) {
        (Int((rect.width * frozen.scale).rounded()), Int((rect.height * frozen.scale).rounded()))
    }

    // MARK: - Tools

    private func toolbarTapped(_ item: CaptureToolbar.Item) {
        switch item {
        case .tool(let t): setTool(tool == t ? nil : t)
        case .undo: undo()
        case .save: perform(.save)
        case .edit: perform(.edit)
        case .cancel: session?.complete(image: nil, scale: frozen.scale, action: nil)
        case .copy: perform(.copy)
        }
    }

    private func setTool(_ t: CaptureTool?) {
        commitPendingArrow()
        arrowStart = nil
        tool = t
        redrawMarks()
        refresh()
        if let pointer { updateCursor(at: pointer) }
    }

    private func commitPendingArrow() {
        if let (a, b) = pendingArrow {
            addMark(.arrow(from: a, to: b))
            pendingArrow = nil
        }
    }

    private func undo() {
        if pendingArrow != nil {
            pendingArrow = nil
        } else if arrowStart != nil {
            arrowStart = nil
        } else if let previous = history.popLast() {
            marks = previous
        }
        redrawMarks()
    }

    private func erase(at p: NSPoint) {
        let before = marks.count
        marks.removeAll { CaptureInk.hits($0, at: p) }
        if marks.count != before {
            erasedInDrag = true
            redrawMarks()
        }
    }

    // MARK: - Mouse

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        session?.focus(self)
    }

    override func mouseExited(with event: NSEvent) {
        if selection == nil {
            hoverRect = nil
            refresh()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pointer = p
        session?.focus(self)
        if selection == nil {
            // Redraw only when the pointer crosses into another window, not on every pixel.
            let snap = snapRect(at: p)
            if snap != hoverRect {
                hoverRect = snap
                refresh()
            }
        } else if arrowStart != nil, let selection {
            pointer = clamp(p, to: selection)
            redrawMarks()
        }
        updateCursor(at: p)
    }

    private func updateCursor(at p: NSPoint) {
        if let h = handle(at: p) {
            switch h {
            case .left, .right: NSCursor.resizeLeftRight.set()
            case .top, .bottom: NSCursor.resizeUpDown.set()
            default: NSCursor.crosshair.set()
            }
        } else if let selection, selection.contains(p) {
            if tool != nil {
                NSCursor.crosshair.set()
            } else {
                NSCursor.openHand.set()
            }
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        if let tool, let selection, handle(at: p) == nil {
            guard selection.contains(p) else { return }
            let q = clamp(p, to: selection)
            switch tool {
            case .pen:
                commitPendingArrow()
                liveMark = .pen([q])
                drag = .drawing
            case .mosaic:
                commitPendingArrow()
                liveMark = .mosaic([q])
                drag = .drawing
            case .eraser:
                commitPendingArrow()
                history.append(marks)
                erasedInDrag = false
                drag = .erasing
                lastEraserPoint = q
                erase(at: q)
            case .arrow:
                if let a = arrowStart {
                    // Second click: the arrow waits for a right click to confirm.
                    arrowStart = nil
                    if hypot(q.x - a.x, q.y - a.y) > 4 {
                        pendingArrow = (a, q)
                    }
                    drag = .none
                } else {
                    commitPendingArrow()
                    drag = .arrowing(start: q)
                }
            }
            redrawMarks()
            refresh()
            return
        }
        if tool == nil, event.clickCount >= 2, let selection, selection.contains(p) {
            perform(.copy)
            return
        }
        if let h = handle(at: p), let selection {
            drag = .resizing(h, original: selection)
        } else if tool == nil, let selection, selection.contains(p) {
            drag = .moving(offset: NSPoint(x: p.x - selection.minX, y: p.y - selection.minY))
            NSCursor.closedHand.set()
        } else if tool == nil || selection == nil {
            drag = .pending(start: p)
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        switch drag {
        case .drawing:
            guard let selection else { return }
            let q = clamp(p, to: selection)
            switch liveMark {
            case .pen(var pts):
                pts.append(q)
                liveMark = .pen(pts)
            case .mosaic(var pts):
                pts.append(q)
                liveMark = .mosaic(pts)
            default:
                break
            }
            redrawMarks()
            return
        case .arrowing(let start):
            guard let selection else { return }
            let q = clamp(p, to: selection)
            liveMark = hypot(q.x - start.x, q.y - start.y) > 4 ? .arrow(from: start, to: q) : nil
            redrawMarks()
            return
        case .erasing:
            // Check along the whole way the pointer went, not only where events landed.
            let from = lastEraserPoint ?? p
            let steps = max(1, Int(hypot(p.x - from.x, p.y - from.y) / 3))
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                erase(at: NSPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t))
            }
            lastEraserPoint = p
            return
        case .pending(let start):
            guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
            drag = .selecting(start: start)
            session?.didBeginSelection(on: self)
            resetMarks()
            selection = Self.rect(start, p)
        case .selecting(let start):
            selection = Self.rect(start, p)
        case .moving(let offset):
            guard var r = selection else { return }
            r.origin = NSPoint(x: p.x - offset.x, y: p.y - offset.y)
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
            r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
            selection = r
        case .resizing(let h, let o):
            var minX = o.minX, maxX = o.maxX, minY = o.minY, maxY = o.maxY
            switch h {
            case .topLeft: minX = p.x; maxY = p.y
            case .top: maxY = p.y
            case .topRight: maxX = p.x; maxY = p.y
            case .right: maxX = p.x
            case .bottomRight: maxX = p.x; minY = p.y
            case .bottom: minY = p.y
            case .bottomLeft: minX = p.x; minY = p.y
            case .left: minX = p.x
            }
            selection = Self.rect(NSPoint(x: minX, y: minY), NSPoint(x: maxX, y: maxY))
        case .none:
            return
        }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        switch drag {
        case .erasing:
            // Nothing was wiped: this drag is not an undo step.
            if !erasedInDrag { history.removeLast() }
            lastEraserPoint = nil
            drag = .none
            redrawMarks()
            refresh()
            return
        case .drawing:
            if let liveMark { addMark(liveMark) }
            liveMark = nil
            drag = .none
            redrawMarks()
            refresh()
            return
        case .arrowing(let start):
            if case .arrow = liveMark, let liveMark {
                // Dragged: the arrow is done.
                addMark(liveMark)
            } else {
                // A click: wait for the second point.
                arrowStart = start
                pointer = start
            }
            liveMark = nil
            drag = .none
            redrawMarks()
            refresh()
            return
        case .pending:
            // A click without dragging takes the window (or screen) under the pointer.
            if selection == nil {
                session?.didBeginSelection(on: self)
                selection = snapRect(at: p)
            }
        default:
            break
        }
        drag = .none
        if let s = selection {
            if s.width < 2 || s.height < 2 {
                selection = nil
                hoverRect = snapRect(at: p)
                resetMarks()
            } else {
                selection = pixelAligned(s)
            }
        }
        redrawMarks()
        refresh()
        updateCursor(at: p)
    }

    /// Right click confirms an arrow placed by clicks; otherwise it drops the selection, or
    /// leaves when there is none (as in Snipaste).
    override func rightMouseDown(with event: NSEvent) {
        if pendingArrow != nil {
            commitPendingArrow()
            redrawMarks()
        } else if arrowStart != nil {
            arrowStart = nil
            redrawMarks()
        } else if tool != nil {
            setTool(nil)
        } else if selection != nil {
            selection = nil
            hoverRect = snapRect(at: convert(event.locationInWindow, from: nil))
            drag = .none
            resetMarks()
            refresh()
        } else {
            session?.complete(image: nil, scale: frozen.scale, action: nil)
        }
    }

    // MARK: - Keys

    /// ⌘ shortcuts reach the app's menus before keyDown. The editor's menu has ⌘C (复制结果),
    /// ⌘S (导出) and ⌘Z (撤销) too, and would act on the editor's picture instead of this
    /// capture, so the overlay takes them first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        switch key {
        case "c": perform(.copy)
        case "s": perform(.save)
        case "z": undo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch event.keyCode {
        case 53: // Esc
            session?.complete(image: nil, scale: frozen.scale, action: nil)
            return
        case 36, 76: // Return, Enter
            perform(.copy)
            return
        case 123, 124, 125, 126: // Arrows nudge the selection; Shift moves 10 pt.
            guard var r = selection, marks.isEmpty else { return }
            let step: CGFloat = flags.contains(.shift) ? 10 : 1 / frozen.scale
            switch event.keyCode {
            case 123: r.origin.x -= step
            case 124: r.origin.x += step
            case 125: r.origin.y -= step
            default: r.origin.y += step
            }
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
            r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
            selection = r
            refresh()
            return
        default:
            break
        }
        if flags.contains(.command) {
            switch chars {
            case "c": perform(.copy); return
            case "s": perform(.save); return
            case "z": undo(); return
            default: break
            }
        } else if selection != nil {
            switch chars {
            case "e": perform(.edit); return
            case "p": setTool(tool == .pen ? nil : .pen); return
            case "a": setTool(tool == .arrow ? nil : .arrow); return
            case "m": setTool(tool == .mosaic ? nil : .mosaic); return
            case "x": setTool(tool == .eraser ? nil : .eraser); return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    // MARK: - Result

    private func perform(_ action: CaptureAction) {
        // Return or E without a selection takes what is highlighted.
        if selection == nil, let hoverRect {
            selection = hoverRect
        }
        commitPendingArrow()
        guard let selection else { return }
        if action == .edit {
            guard let clean = renderSelection(selection, withMarks: false) else { return }
            session?.complete(image: clean, marks: pixelMarks(in: selection), scale: frozen.scale, action: action)
        } else {
            guard let image = renderSelection(selection) else { return }
            session?.complete(image: image, scale: frozen.scale, action: action)
        }
    }

    private func pixelMarks(in rect: NSRect) -> [CapturePixelMark] {
        let s = frozen.scale
        func px(_ p: NSPoint) -> CGPoint { CGPoint(x: (p.x - rect.minX) * s, y: (p.y - rect.minY) * s) }
        return marks.map { mark in
            switch mark {
            case .pen(let pts): CapturePixelMark(kind: .pen, points: pts.map(px), width: CaptureInk.penWidth * s)
            case .arrow(let a, let b): CapturePixelMark(kind: .arrow, points: [px(a), px(b)], width: CaptureInk.arrowWidth * s)
            case .mosaic(let pts): CapturePixelMark(kind: .mosaic, points: pts.map(px), width: CaptureInk.mosaicWidth * s)
            }
        }
    }

    /// The selected pixels with the marks burned in, as a new image (so the full-screen capture
    /// can be freed right away).
    private func renderSelection(_ rect: NSRect, withMarks: Bool = true) -> CGImage? {
        let s = frozen.scale
        let width = Int((rect.width * s).rounded()), height = Int((rect.height * s).rounded())
        guard width >= 1, height >= 1, let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: frozen.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        // Same coordinates as the overlay: points, bottom-left origin.
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.interpolationQuality = .none
        ctx.draw(frozen.image, in: bounds)
        guard withMarks else { return ctx.makeImage() }

        let mosaicPath = CGMutablePath()
        for case .mosaic(let pts) in marks {
            mosaicPath.addPath(CaptureInk.polyline(pts))
        }
        if !mosaicPath.isEmpty, let mosaicImage {
            ctx.saveGState()
            ctx.addPath(mosaicPath)
            ctx.setLineWidth(CaptureInk.mosaicWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.draw(mosaicImage, in: bounds)
            ctx.restoreGState()
        }

        ctx.interpolationQuality = .high
        ctx.setStrokeColor(CaptureInk.color.cgColor)
        ctx.setFillColor(CaptureInk.color.cgColor)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for mark in marks {
            switch mark {
            case .pen(let pts):
                ctx.setLineWidth(CaptureInk.penWidth)
                ctx.addPath(CaptureInk.polyline(pts))
                ctx.strokePath()
            case .arrow(let a, let b):
                let parts = CaptureInk.arrowParts(from: a, to: b)
                ctx.setLineWidth(CaptureInk.arrowWidth)
                ctx.addPath(parts.shaft)
                ctx.strokePath()
                ctx.addPath(parts.head)
                ctx.fillPath()
            case .mosaic:
                break
            }
        }
        return ctx.makeImage()
    }
}

/// Draws only; clicks go to the overlay view underneath.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// "1280 × 720" above the selection.
final class CaptureSizeLabel: NSView {
    var text = "" { didSet { needsDisplay = true } }

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.white]
    }

    func sizeToFit() {
        let size = (text as NSString).size(withAttributes: attributes)
        setFrameSize(NSSize(width: ceil(size.width) + 14, height: ceil(size.height) + 6))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(at: NSPoint(x: 7, y: 3), withAttributes: attributes)
    }
}

/// 画笔 箭头 马赛克 | 撤销 | 保存 精修 | ✕ ✓ — one dark bar of icon buttons, drawn by hand so it
/// looks the same on every system version.
final class CaptureToolbar: NSView {
    enum Item: Equatable {
        case tool(CaptureTool)
        case undo
        case save
        case edit
        case cancel
        case copy
    }

    private struct Slot {
        let item: Item?
        let symbol: String
        let tip: String
        var frame: NSRect = .zero
    }

    static let buttonSize: CGFloat = 30
    private static let pad: CGFloat = 5
    private static let gap: CGFloat = 2
    private static let separator: CGFloat = 11

    private var slots: [Slot] = []
    private let onTap: (Item) -> Void
    private var hovered: Int?
    private var pressed: Int?

    var selectedTool: CaptureTool? { didSet { if oldValue != selectedTool { needsDisplay = true } } }
    var canUndo = false { didSet { if oldValue != canUndo { needsDisplay = true } } }

    init(onTap: @escaping (Item) -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        let layout: [Slot] = [
            Slot(item: .tool(.pen), symbol: "pencil.tip", tip: "画笔 (P)"),
            Slot(item: .tool(.arrow), symbol: "arrow.up.right", tip: "箭头 (A)：拖动画出；或点两下定起点和终点，右键确认"),
            Slot(item: .tool(.mosaic), symbol: "checkerboard.rectangle", tip: "马赛克 (M)"),
            Slot(item: .tool(.eraser), symbol: "eraser", tip: "橡皮擦 (X)：划过标注即可擦掉"),
            Slot(item: nil, symbol: "", tip: ""),
            Slot(item: .undo, symbol: "arrow.uturn.backward", tip: "撤销 (⌘Z)"),
            Slot(item: nil, symbol: "", tip: ""),
            Slot(item: .save, symbol: "square.and.arrow.down", tip: "保存 (⌘S)"),
            Slot(item: .edit, symbol: "slider.horizontal.3", tip: "精修 (E)：在猫猫藏藏里细调、自动识别打码、压缩；标注仍可修改，按住眼睛可看原图"),
            Slot(item: nil, symbol: "", tip: ""),
            Slot(item: .cancel, symbol: "xmark", tip: "取消 (Esc)"),
            Slot(item: .copy, symbol: "checkmark", tip: "复制到剪贴板 (↩ 或双击)"),
        ]
        var x = Self.pad
        for var slot in layout {
            if slot.item == nil {
                slot.frame = NSRect(x: x, y: Self.pad, width: Self.separator, height: Self.buttonSize)
                x += Self.separator
            } else {
                slot.frame = NSRect(x: x, y: Self.pad, width: Self.buttonSize, height: Self.buttonSize)
                x += Self.buttonSize + Self.gap
            }
            slots.append(slot)
        }
        setFrameSize(NSSize(width: x - Self.gap + Self.pad, height: Self.buttonSize + Self.pad * 2))
        wantsLayer = true
        for slot in slots where slot.item != nil {
            addToolTip(slot.frame, owner: slot.tip as NSString, userData: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    private func index(at p: NSPoint) -> Int? {
        slots.firstIndex { $0.item != nil && $0.frame.contains(p) }
    }

    override func mouseMoved(with event: NSEvent) {
        let i = index(at: convert(event.locationInWindow, from: nil))
        if i != hovered {
            hovered = i
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        pressed = index(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let i = index(at: convert(event.locationInWindow, from: nil))
        let tapped = pressed
        pressed = nil
        needsDisplay = true
        if let i, i == tapped, let item = slots[i].item {
            if item == .undo && !canUndo { return }
            onTap(item)
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    func removeTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        removeAllToolTips()
    }

    override func draw(_ dirtyRect: NSRect) {
        let bar = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor(white: 0.13, alpha: 0.94).setFill()
        bar.fill()
        NSColor(white: 1, alpha: 0.12).setStroke()
        bar.lineWidth = 1
        bar.stroke()

        for (i, slot) in slots.enumerated() {
            guard let item = slot.item else {
                NSColor(white: 1, alpha: 0.16).setFill()
                NSRect(x: slot.frame.midX - 0.5, y: slot.frame.minY + 8, width: 1, height: slot.frame.height - 16).fill()
                continue
            }
            let isSelected: Bool = {
                if case .tool(let t) = item { return t == selectedTool }
                return false
            }()
            let disabled = item == .undo && !canUndo
            let box = NSBezierPath(roundedRect: slot.frame.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
            if isSelected {
                NSColor.controlAccentColor.setFill()
                box.fill()
            } else if !disabled, i == pressed {
                NSColor(white: 1, alpha: 0.24).setFill()
                box.fill()
            } else if !disabled, i == hovered {
                NSColor(white: 1, alpha: 0.13).setFill()
                box.fill()
            }

            let tint: NSColor
            if disabled {
                tint = NSColor(white: 1, alpha: 0.3)
            } else if isSelected {
                tint = .white
            } else if item == .copy {
                tint = NSColor(srgbRed: 0.27, green: 0.84, blue: 0.47, alpha: 1)
            } else if case .tool(.pen) = item {
                tint = CaptureInk.color.blended(withFraction: 0.25, of: .white) ?? CaptureInk.color
            } else {
                tint = NSColor(white: 1, alpha: 0.9)
            }
            let weight: NSFont.Weight = item == .copy || item == .cancel ? .bold : .medium
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: weight)
                .applying(.init(paletteColors: [tint]))
            if let image = NSImage(systemSymbolName: slot.symbol, accessibilityDescription: slot.tip)?
                .withSymbolConfiguration(config) {
                let size = image.size
                image.draw(in: NSRect(
                    x: slot.frame.midX - size.width / 2,
                    y: slot.frame.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                ))
            }
        }
    }
}
