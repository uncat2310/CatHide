import AppKit
import MosaicCore
import QuartzCore
import SwiftUI

/// What the user chose for the selected area.
enum CaptureAction {
    case copy
    case feature(Feature, CaptureRegion)
    case spanning
    case save
    case edit
}

/// Snipaste-style capture: every display is frozen, the user drags a region (or clicks a window),
/// then copies, saves or sends it to the editor. All frozen images are dropped when it closes.
@MainActor
final class CaptureSession {
    /// `marks` are filled only for .edit: then `image` is the clean capture and the marks
    /// travel separately so the editor can still change them.
    typealias Finish = (_ image: CGImage?, _ marks: [MosaicStroke], _ scale: CGFloat, _ action: CaptureAction?)
        -> Void

    private var panels: [CapturePanel] = []
    private var views: [CaptureOverlayView] = []
    private let finish: Finish
    private var done = false
    private let screens: [FrozenScreen]
    private var spanningRect: CGRect?

    func previewSpan(from view: CaptureOverlayView, rect: CGRect) {
        let frames = screens.filter {
            $0.screen.frame.intersection(rect).width > 1 && $0.screen.frame.intersection(rect).height > 1
        }
        guard frames.count > 1 else {
            if spanningRect != nil { didBeginSelection(on: view) }
            spanningRect = nil
            return
        }
        spanningRect = rect
        for (frozen, other) in zip(screens, views) where other !== view {
            let frame = frozen.screen.frame
            let piece = frame.intersection(rect)
            other.preview(piece.isNull ? nil : piece.offsetBy(dx: -frame.minX, dy: -frame.minY))
        }
    }

    func finishSpan() -> Bool {
        guard let rect = spanningRect else { return false }
        spanningRect = nil
        let parts = screens.filter { $0.screen.frame.intersects(rect) }
        let scale = parts.map(\.scale).max() ?? 1
        guard
            let output = Raster.make(
                Int((rect.width * scale).rounded()), Int((rect.height * scale).rounded()),
                draw: { ctx in
                    ctx.scaleBy(x: scale, y: scale)
                    for part in parts {
                        ctx.draw(part.image, in: part.screen.frame.offsetBy(dx: -rect.minX, dy: -rect.minY))
                    }
                })
        else {
            cancel()
            return true
        }
        complete(image: output, scale: scale, action: .spanning)
        return true
    }

    init(screens: [FrozenScreen], finish: @escaping Finish) {
        self.finish = finish
        self.screens = screens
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

    func allowSystemSheet(_ active: Bool) {
        for panel in panels { panel.level = active ? .normal : .screenSaver }
    }

    /// Pressing the shortcut again while selecting cancels.
    func cancel() {
        complete(image: nil, marks: [], scale: 1, action: nil)
    }

    func complete(image: CGImage?, marks: [MosaicStroke] = [], scale: CGFloat, action: CaptureAction?) {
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
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
            defer: false)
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

private extension MosaicStroke {
    static func captureArrow(_ points: [CGPoint], width: CGFloat) -> Self {
        MosaicStroke(tool: .arrow, diameter: width, points: points, color: .red)
    }

    var arrowPaths: (shaft: CGPath, head: CGPath, width: CGFloat) {
        MosaicRenderer.arrowPaths(from: points[0], to: points[points.count - 1], width: diameter,
                                  control: points.count == 3 ? points[1] : nil)
    }
}

private struct PlacingArrow {
    var gesture: ArrowGesture
    var width: CGFloat

    mutating func mark(to target: CGPoint, in selection: CGRect) -> MosaicStroke? {
        guard hypot(target.x - gesture.start.x, target.y - gesture.start.y) > 4 else { return nil }
        return .captureArrow(gesture.points(to: target, inside: selection), width: width)
    }
}

enum CaptureInk {
    static let color = NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)

    static func polyline(_ points: [NSPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: first)  // a click leaves a dot
        } else {
            for p in points.dropFirst() { path.addLine(to: p) }
        }
        return path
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
        case arrowing(PlacingArrow)
        /// Wiping marks away.
        case erasing
    }

    private let frozen: FrozenScreen
    private weak var session: CaptureSession?

    private var hoverRect: NSRect?
    private var clickedWindow: CGWindowID?
    private var selection: NSRect? {
        didSet {
            if selection != oldValue {
                clickedWindow = nil
                if inline != nil { endTranslation() }
                if let selection { withoutAnimation { masks.resizeCover(to: selection) } }
            }
        }
    }
    private var palette: NSHostingView<PaletteView>?
    private var privacyTask: Task<Void, Never>?
    private var privacyAfter: Int?
    private var privacyStatus: String?
    private var privacyLocked: Bool { privacyAfter != nil && privacyLayer.path == nil }
    private let privacyLayer = CAShapeLayer()

    private let translatedLayer = CALayer()
    private var inline: InlineTranslation?
    private var translationBar: NSHostingView<InlineTranslationBar>?
    private var translationList: NSHostingView<InlinePairList>?
    private var appleHost: NSView?
    private var priorMarks: [MosaicStroke] = []

    private var drag: Drag = .none

    private var tool: MosaicTool?
    // One undo entry per gesture. Positions are in points until export.
    private var marks: [MosaicStroke] = []
    private var erased = StrokeErasures()
    private var liveMark: MosaicStroke?
    /// Arrow by clicks: first point set, waiting for the second.
    private var arrowStart: PlacingArrow?
    /// Arrow by clicks: both points set, waiting for a right click (or any other action) to confirm.
    private var pendingArrow: MosaicStroke?
    private var penWidth: CGFloat { CGFloat(InkSettings.shared.pixels(for: .pen)) / frozen.scale }
    private var arrowWidth: CGFloat { CGFloat(InkSettings.shared.pixels(for: .arrow)) / frozen.scale }
    private var pointer: NSPoint?
    private let masks = CaptureMasks()

    /// Holds the layers; added first so the label and toolbar stay above it.
    private let canvas = PassthroughView()
    private let imageLayer = CALayer()
    private let marksLayer = CALayer()
    private let marksClip = CAShapeLayer()
    private let inkLayer = CALayer()
    private var inkLayers: [CGFloat: CAShapeLayer] = [:]
    private let headLayer = CAShapeLayer()
    private let previewInk = CAShapeLayer()
    private let previewHead = CAShapeLayer()
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let brushRing = CAShapeLayer()
    private let brushEdge = CAShapeLayer()
    private let loupe = CaptureLoupe()
    private let sizeLabel = CaptureSizeLabel()
    private var inkBar: NSHostingView<CaptureInkControls>?
    private var inkWheel = InkWheel()
    private lazy var toolbar = CaptureToolbar(availableWidth: frozen.screen.frame.width) { [weak self] item in
        self?.toolbarTapped(item)
    }

    init(frozen: FrozenScreen, session: CaptureSession) {
        self.frozen = frozen
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true

        imageLayer.contents = frozen.image
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest

        previewInk.fillColor = nil
        previewInk.strokeColor = CaptureInk.color.cgColor
        previewInk.lineCap = .round
        previewInk.lineJoin = .round
        for head in [headLayer, previewHead] {
            head.fillColor = CaptureInk.color.cgColor
            head.lineJoin = .round
        }
        for shape in [previewInk, previewHead, headLayer] {
            shape.contentsScale = frozen.scale
        }

        marksClip.fillColor = NSColor.black.cgColor
        marksLayer.mask = marksClip
        privacyLayer.fillColor = CGColor(gray: 0, alpha: 1)
        for sub in [masks.layer, inkLayer, headLayer, previewInk, previewHead] {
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
        for ring in [brushRing, brushEdge] {
            ring.fillColor = nil
            ring.contentsScale = frozen.scale
        }
        brushRing.lineWidth = 2
        brushRing.strokeColor = NSColor.white.cgColor
        brushEdge.lineWidth = 1
        brushEdge.strokeColor = NSColor.black.cgColor
        canvas.wantsLayer = true
        // Automatic redactions must never be opened by the eraser preview.
        for sub in [imageLayer, translatedLayer, marksLayer, privacyLayer, dimLayer, borderLayer, handleLayer, brushRing, brushEdge] {
            canvas.layer?.addSublayer(sub)
        }
        addSubview(canvas)
        addSubview(sizeLabel)
        addSubview(loupe)
        loupe.isHidden = true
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
            for l in [
                imageLayer, marksLayer, masks.layer, inkLayer, headLayer, previewInk, previewHead,
                privacyLayer, marksClip, brushRing, brushEdge,
            ] {
                l.frame = bounds
            }
        }
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
                owner: self
            ))
    }

    /// Drops the frozen screen from the layers right away instead of waiting for the view to go.
    func releaseImages() {
        privacyTask?.cancel()
        closePalette()
        endTranslation()
        // Tracking areas keep their owner alive; without this the view (and the whole frozen
        // screen it holds) would never be freed.
        trackingAreas.forEach(removeTrackingArea)
        toolbar.track(nil)
        toolbar.removeFromSuperview()
        inkBar?.removeFromSuperview()
        inkBar = nil
        withoutAnimation {
            imageLayer.contents = nil
            masks.reset()
        }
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

    func preview(_ rect: CGRect?) {
        hoverRect = rect
        loupe.isHidden = true
        refresh()
    }

    func clearSelection() {
        selection = nil
        hoverRect = nil
        drag = .none
        resetMarks()
        refresh()
    }

    private func resetMarks() {
        closePalette()
        privacyTask?.cancel()
        privacyTask = nil
        privacyAfter = nil
        privacyStatus = nil
        withoutAnimation { privacyLayer.path = nil }
        // End the preview first. Its saved annotations belong to the old selection.
        endTranslation()
        erased = StrokeErasures()
        marks.removeAll()
        liveMark = nil
        arrowStart = nil
        pendingArrow = nil
        tool = nil
        updateBrushRing(at: nil)
        redrawMarks()
    }

    // MARK: - Geometry

    /// The topmost window under the point, or the whole screen.
    private func snapRect(at point: NSPoint) -> NSRect {
        frozen.windows.first { $0.0.contains(point) }?.0 ?? bounds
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
        let x0 = (r.minX * s).rounded() / s
        let y0 = (r.minY * s).rounded() / s
        let x1 = (r.maxX * s).rounded() / s
        let y1 = (r.maxY * s).rounded() / s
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
        var lines: [CGFloat: CGMutablePath] = [:]
        func stroke(_ line: CGPath, width: CGFloat) {
            if lines[width] == nil { lines[width] = CGMutablePath() }
            lines[width]?.addPath(line)
        }
        let heads = CGMutablePath()
        for (i, mark) in marks.enumerated() where mark.isAnnotation {
            if let clipped = erased[i] {
                heads.addPath(clipped)
            } else if mark.tool == .pen {
                stroke(CaptureInk.polyline(mark.points), width: mark.diameter)
            } else {
                let parts = mark.arrowPaths
                stroke(parts.shaft, width: parts.width)
                heads.addPath(erased.isEmpty ? parts.head : parts.head.normalized())
            }
        }
        withoutAnimation {
            masks.update(marks, erased: erased, drawing: liveMark, selection: selection, scale: frozen.scale) {
                if let inline { return inline.result ?? inline.source }
                guard let rect = selection else { return nil }
                // Never sample a hidden pixel into a neighbouring block or blur.
                if privacyLayer.path != nil { return renderSelection(rect, withMarks: false) }
                let s = frozen.scale
                return frozen.image.cropping(to: CGRect(x: rect.minX * s, y: (bounds.maxY - rect.maxY) * s,
                                                        width: rect.width * s, height: rect.height * s).integral)
            }
            // One path per width keeps mixed marks cheap without re-stroking old ink.
            for width in inkLayers.keys where lines[width] == nil {
                inkLayers.removeValue(forKey: width)?.removeFromSuperlayer()
            }
            for (width, path) in lines {
                let layer = inkLayers[width] ?? CAShapeLayer()
                if layer.superlayer == nil {
                    layer.fillColor = nil
                    layer.strokeColor = CaptureInk.color.cgColor
                    layer.lineCap = .round
                    layer.lineJoin = .round
                    layer.lineWidth = width
                    layer.contentsScale = frozen.scale
                    inkLayer.addSublayer(layer)
                    inkLayers[width] = layer
                }
                layer.frame = bounds
                layer.path = path
            }
            headLayer.path = heads
            updateEraserPreview()
        }
        redrawInkPreview()
        toolbar.canUndo = privacyAfter != nil || inline != nil || !marks.isEmpty || pendingArrow != nil || arrowStart != nil
    }

    /// Dragging updates just two paths. Committed strokes, the mosaic and the
    /// clip mask only need rebuilding on a change to the underlying selection.
    private func redrawInkPreview() {
        var line: CGPath?
        var width: CGFloat = 1
        var head: CGPath?
        var alpha: Float = 1
        if let liveMark, liveMark.tool == .pen {
            line = CaptureInk.polyline(liveMark.points)
            width = liveMark.diameter
        } else if let liveMark, liveMark.tool == .arrow {
            let parts = liveMark.arrowPaths
            (line, head, width) = (parts.shaft, parts.head, parts.width)
        } else if arrowStart != nil || pendingArrow != nil {
            alpha = 0.7
            let outline = CGMutablePath()
            var preview = pendingArrow
            if var placing = arrowStart {
                let a = placing.gesture.start
                outline.addEllipse(in: NSRect(x: a.x - 3, y: a.y - 3, width: 6, height: 6))
                if let pointer, let selection { preview = placing.mark(to: pointer, in: selection) }
            }
            if let parts = preview?.arrowPaths {
                outline.addPath(parts.head)
                line = parts.shaft
                width = parts.width
            }
            head = outline
        }
        withoutAnimation {
            previewInk.opacity = alpha
            previewHead.opacity = alpha
            previewInk.lineWidth = width
            previewInk.path = line
            previewHead.path = head
        }
    }

    private func refresh() {
        let shown = selection ?? hoverRect
        if toolbar.rootView.protected != (privacyAfter != nil) { toolbar.rootView.protected = privacyAfter != nil }
        if toolbar.rootView.locked != privacyLocked { toolbar.rootView.locked = privacyLocked }
        if selection != nil || hoverRect == nil { loupe.isHidden = true }
        withoutAnimation {
            let dim = CGMutablePath()
            dim.addRect(bounds)
            if let shown { dim.addRect(shown) }
            dimLayer.frame = bounds
            dimLayer.path = dim
            borderLayer.frame = bounds
            borderLayer.path = shown.map { CGPath(rect: $0.insetBy(dx: -0.75, dy: -0.75), transform: nil) }
            handleLayer.frame = bounds
            if let selection, !isDraggingNewSelection, !isMarking, privacyAfter == nil {
                let path = CGMutablePath()
                for (_, r) in handleRects(for: selection) {
                    path.addEllipse(in: r)
                }
                handleLayer.path = path
            } else {
                handleLayer.path = nil
            }
            updateEraserPreview()
        }

        if let shown {
            let px = pixelSize(of: shown)
            sizeLabel.text = privacyStatus ?? "\(px.width) × \(px.height)"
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
            positionTranslationBar(at: selection)
            positionInkBar(at: selection)
        } else {
            translationBar?.isHidden = true
            translationList?.isHidden = true
            toolbar.isHidden = true
            inkBar?.isHidden = true
        }

        // Toolbar moved above the selection: the size goes inside its top-left corner instead.
        if let shown, !toolbar.isHidden, !sizeLabel.isHidden,
            toolbar.frame.insetBy(dx: -2, dy: -2).intersects(sizeLabel.frame)
            || (inkBar?.isHidden == false && inkBar?.frame.intersects(sizeLabel.frame) == true)
        {
            sizeLabel.setFrameOrigin(NSPoint(x: shown.minX + 6, y: shown.maxY - sizeLabel.frame.height - 6))
        }
    }

    /// Keep every primary action stationary when switching tools. The small row
    /// opens away from the selection or beside the main strip at a display edge.
    private func positionInkBar(at selection: NSRect) {
        guard let tool, !privacyLocked, palette == nil else {
            inkBar?.isHidden = true
            return
        }
        if inkBar?.rootView.tool != tool {
            inkBar?.removeFromSuperview()
            let host = CaptureInkBar(rootView: CaptureInkControls(tool: tool) { [weak self] shape in
                self?.updatePendingArrow(shape: shape)
            })
            host.setFrameSize(host.fittingSize)
            addSubview(host)
            inkBar = host
        }
        guard let bar = inkBar else { return }
        let t = toolbar.frame
        let screen = bounds.insetBy(dx: 4, dy: 4)
        let size = bar.frame.size
        let gap: CGFloat = 6
        let below = CGPoint(x: t.minX, y: t.minY - gap - size.height)
        let above = CGPoint(x: t.minX, y: t.maxY + gap)
        let beside = CGPoint(x: t.minX - size.width - gap, y: t.midY - size.height / 2)
        let right = CGPoint(x: t.maxX + gap, y: beside.y)
        let away = t.midY < selection.midY ? below : above
        let oppositeTop = CGPoint(x: t.minX, y: selection.maxY + gap)
        let oppositeBottom = CGPoint(x: t.minX, y: selection.minY - size.height - gap)
        let choices = [away, beside, right, above, below, oppositeTop, oppositeBottom]
            .map { CGRect(origin: $0, size: size) }
            .filter { screen.contains($0) && !t.intersects($0) }
        let free = choices.first { !$0.intersects(selection) }
        bar.setFrameOrigin((free ?? choices.first)?.origin ?? above)
        bar.isHidden = false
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
        if item != .feature(.palette) { closePalette() }
        switch item {
        case .feature(let feature): launch(feature)
        case .tool(let t): setTool(tool == t ? nil : t)
        case .undo: undo()
        case .save: perform(.save)
        case .edit: perform(.edit)
        case .cancel: session?.complete(image: nil, scale: frozen.scale, action: nil)
        case .copy: perform(.copy)
        }
    }

    private func setTool(_ t: MosaicTool?) {
        commitPendingArrow()
        arrowStart = nil
        inkWheel = InkWheel()
        tool = t
        redrawMarks()
        refresh()
        if let window { updateCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
    }

    // Only a two-click arrow is editable. Previously committed strokes keep
    // the width and shape they were drawn with.
    private func updatePendingArrow(shape: Bool? = nil) {
        guard tool == .arrow, let selection else { return }
        if var placing = arrowStart {
            placing.width = arrowWidth
            if let shape {
                placing.gesture = ArrowGesture(start: placing.gesture.start, curved: shape)
            }
            arrowStart = placing
        } else if let arrow = pendingArrow {
            var points = arrow.points
            if let shape, let tail = points.first, let tip = points.last {
                var curve = ArrowGesture(start: tail, curved: shape)
                points = curve.points(to: tip, inside: selection)
            }
            pendingArrow = .captureArrow(points, width: arrowWidth)
        } else {
            return
        }
        redrawInkPreview()
    }

    private func commitPendingArrow() {
        if let pending = pendingArrow {
            marks.append(pending)
            pendingArrow = nil
        }
    }

    private func undo() {
        guard !isDraggingAnything else { return }
        if pendingArrow != nil {
            pendingArrow = nil
        } else if arrowStart != nil {
            arrowStart = nil
        } else if let depth = privacyAfter, marks.count <= depth {
            privacyTask?.cancel()
            privacyTask = nil
            privacyStatus = nil
            privacyAfter = nil
            withoutAnimation {
                privacyLayer.path = nil
                masks.reset()
            }
            refresh()
        } else if let last = marks.popLast() {
            if last.tool == .eraser { erased = StrokeErasures(marks, includeMosaic: true) }
        } else if inline != nil {
            endTranslation()
            refresh()
        }
        redrawMarks()
    }

    // The live wipe only changes the existing clip mask. Build vector
    // fragments once at mouse-up so fast swipes don't miss a line.
    private func updateEraserPreview() {
        var clip = selection.map { CGPath(rect: $0, transform: nil) }
        if let liveMark, liveMark.tool == .eraser {
            clip = clip?.subtracting(StrokeErasures.outline(liveMark))
        }
        marksClip.path = clip
    }

    // MARK: - Mouse

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        session?.focus(self)
    }

    override func mouseExited(with event: NSEvent) {
        toolbar.track(nil)
        updateBrushRing(at: nil)
        if selection == nil {
            hoverRect = nil
            refresh()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        session?.focus(self)
        if overToolbar(p) {
            pointer = nil
            updateCursor(at: p)
            return
        }
        pointer = p
        if selection == nil {
            loupe.update(at: p, source: frozen, in: bounds)
            // Redraw only when the pointer crosses into another window, not on every pixel.
            let snap = snapRect(at: p)
            if snap != hoverRect {
                hoverRect = snap
                refresh()
            }
        } else if arrowStart != nil, let selection {
            pointer = clamp(p, to: selection)
            redrawInkPreview()
        }
        updateCursor(at: p)
    }

    private func overToolbar(_ point: NSPoint) -> Bool {
        [toolbar, inkBar, translationBar, translationList, palette].contains {
            guard let view = $0, !view.isHidden else { return false }
            return view.frame.contains(point)
        }
    }

    private func updateBrushRing(at p: NSPoint?) {
        guard tool == .mosaic || tool == .eraser || brushRing.path != nil else { return }
        withoutAnimation {
            guard let p, let tool, tool == .mosaic || tool == .eraser,
                  selection?.contains(p) == true, !overToolbar(p), !privacyLocked, palette == nil,
                  handle(at: p) == nil || isMarking else {
                brushRing.path = nil
                brushEdge.path = nil
                return
            }
            let d = CGFloat(InkSettings.shared.pixels(for: tool)) / frozen.scale
            let path = d >= 4 ? CGPath(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d),
                                       transform: nil) : nil
            for ring in [brushRing, brushEdge] {
                ring.lineDashPattern = tool == .eraser ? [4, 3] : nil
                ring.path = path
            }
        }
    }

    private func updateCursor(at p: NSPoint) {
        updateBrushRing(at: p)
        toolbar.track(!toolbar.isHidden && toolbar.frame.contains(p) ? toolbar.convert(p, from: self) : nil)
        if overToolbar(p) {
            NSCursor.arrow.set()
        } else if let h = handle(at: p) {
            switch h {
            case .left, .right: NSCursor.resizeLeftRight.set()
            case .top, .bottom: NSCursor.resizeUpDown.set()
            default: NSCursor.crosshair.set()
            }
        } else if let selection, selection.contains(p) {
            if tool != nil || palette != nil {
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
        guard !overToolbar(p) else { return }
        if let palette {
            if let rect = selection, rect.contains(p), rect.width > 0, rect.height > 0 {
                palette.rootView.model.sample(x: (p.x - rect.minX) / rect.width, y: (rect.maxY - p.y) / rect.height)
                showPalette()
            } else if palette.isHidden { showPalette() }
            else { closePalette() }
            refresh()
            return
        }
        guard !privacyLocked else { return }
        if let tool, let selection, handle(at: p) == nil {
            guard selection.contains(p) else { return }
            let q = clamp(p, to: selection)
            switch tool {
            case .pen:
                commitPendingArrow()
                liveMark = MosaicStroke(tool: .pen, diameter: penWidth, points: [q], color: .red)
                drag = .drawing
            case .mosaic, .eraser:
                commitPendingArrow()
                let ink = InkSettings.shared
                let effect = tool == .mosaic ? ink.quickEffect : nil
                liveMark = MosaicStroke(tool: tool, diameter: CGFloat(ink.pixels(for: tool)) / frozen.scale,
                                        points: [q], effectStyle: effect, granularity: effect == .solid ? .fine : .medium)
                drag = tool == .eraser ? .erasing : .drawing
                updateBrushRing(at: q)
            case .rectangle:
                return
            case .arrow:
                if var placing = arrowStart {
                    arrowStart = nil
                    pendingArrow = placing.mark(to: q, in: selection)
                    drag = .none
                } else {
                    commitPendingArrow()
                    let curved = InkSettings.shared.curved != event.modifierFlags.contains(.shift)
                    drag = .arrowing(PlacingArrow(gesture: ArrowGesture(start: q, curved: curved), width: arrowWidth))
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
        guard privacyAfter == nil else { return }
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

    private func appendPoint(_ point: CGPoint) {
        guard let selection else { return }
        let q = clamp(point, to: selection)
        if liveMark?.points.last != q { liveMark?.points.append(q) }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        updateBrushRing(at: p)
        switch drag {
        case .drawing:
            appendPoint(p)
            if let liveMark, liveMark.tool == .mosaic {
                withoutAnimation { masks.preview(liveMark) }
            } else {
                redrawInkPreview()
            }
            return
        case .arrowing(var placing):
            guard let selection else { return }
            liveMark = placing.mark(to: clamp(p, to: selection), in: selection)
            drag = .arrowing(placing)
            redrawInkPreview()
            return
        case .erasing:
            appendPoint(p)
            withoutAnimation { updateEraserPreview() }
            return
        case .pending(let start):
            guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
            drag = .selecting(start: start)
            session?.didBeginSelection(on: self)
            resetMarks()
            selection = Self.rect(start, p)
            if let window {
                let span = Self.rect(start, convert(event.locationInWindow, from: nil))
                session?.previewSpan(from: self, rect: window.convertToScreen(span))
            }
        case .selecting(let start):
            selection = Self.rect(start, p)
            if let window {
                let span = Self.rect(start, convert(event.locationInWindow, from: nil))
                session?.previewSpan(from: self, rect: window.convertToScreen(span))
            }
        case .moving(let offset):
            guard var r = selection else { return }
            r.origin = NSPoint(x: p.x - offset.x, y: p.y - offset.y)
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
            r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
            selection = r
        case .resizing(let h, let o):
            var minX = o.minX
            var maxX = o.maxX
            var minY = o.minY
            var maxY = o.maxY
            switch h {
            case .topLeft:
                minX = p.x
                maxY = p.y
            case .top: maxY = p.y
            case .topRight:
                maxX = p.x
                maxY = p.y
            case .right: maxX = p.x
            case .bottomRight:
                maxX = p.x
                minY = p.y
            case .bottom: minY = p.y
            case .bottomLeft:
                minX = p.x
                minY = p.y
            case .left: minX = p.x
            }
            selection = Self.rect(NSPoint(x: minX, y: minY), NSPoint(x: maxX, y: maxY))
        case .none:
            return
        }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        if case .selecting = drag, session?.finishSpan() == true { return }
        let p = clamp(convert(event.locationInWindow, from: nil))
        pointer = p
        switch drag {
        case .erasing, .drawing:
            appendPoint(p)
            if let liveMark, liveMark.tool != .eraser || erased.apply(liveMark, to: marks[...], includeMosaic: true) {
                marks.append(liveMark)
            }
            liveMark = nil
            drag = .none
            redrawMarks()
            refresh()
            return
        case .arrowing(var placing):
            if let selection, let arrow = placing.mark(to: clamp(p, to: selection), in: selection) {
                marks.append(arrow)
            } else {
                arrowStart = placing
                pointer = placing.gesture.start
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
                selection = pixelAligned(snapRect(at: p))
                clickedWindow = frozen.windows.first { $0.0.contains(p) }?.1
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
        guard !overToolbar(convert(event.locationInWindow, from: nil)) else { return }
        if let palette {
            if palette.isHidden { showPalette() } else { closePalette() }
        } else if pendingArrow != nil {
            commitPendingArrow()
            redrawMarks()
        } else if arrowStart != nil {
            arrowStart = nil
            redrawMarks()
        } else if tool != nil {
            setTool(nil)
        } else if inline != nil {
            endTranslation()
            refresh()
        } else if privacyAfter != nil {
            undo()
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

    // MARK: - Translation inside the frozen selection

    private func beginTranslation() {
        guard let rect = selection, !isDraggingAnything else { NSSound.beep(); return }
        setTool(nil)
        guard let source = renderSelection(rect) else { return }
        // The OCR and optional image service only receive the marked pixels.
        // Keep the original undo chain intact when T or Esc removes the translation.
        priorMarks = marks
        marks = []
        erased = StrokeErasures()
        let model = InlineTranslation(image: source) { [weak self] output in
            guard let self, let inline = self.inline else { return }
            self.translationList?.isHidden = true
            self.withoutAnimation {
                self.translatedLayer.contents = inline.compare ? inline.source : (output ?? inline.source)
                self.masks.reset()
            }
            self.redrawMarks()
            self.window?.makeFirstResponder(self)
        }
        model.showDraft = { [weak self, weak model] image in
            guard let self, let model, self.inline === model, !model.compare else { return }
            self.withoutAnimation { self.translatedLayer.contents = image ?? model.source }
        }
        inline = model
        // Its base already contains the flattened marks.
        redrawMarks()
        withoutAnimation {
            translatedLayer.frame = rect
            translatedLayer.contentsGravity = .resize
            translatedLayer.contents = source
        }
        let host = NSHostingView(rootView: InlineTranslationBar(
            model: model, prepare: { [weak self] in self?.prepareAppleTranslation() },
            toggleList: { [weak self] in self?.toggleTranslationList() }, inPanel: true))
        host.sizingOptions = []
        translationBar = host
        addSubview(host)
        toolbar.rootView.translating = true
        model.start()
        refresh()
    }

    private func prepareAppleTranslation() {
        guard let inline, appleHost == nil else { return }
        if #available(macOS 15, *) {
            let host = NSHostingView(rootView: AppleTranslationRequest(model: inline) { [weak self] in
                guard let self else { return }
                self.session?.allowSystemSheet(false)
                self.appleHost?.removeFromSuperview()
                self.appleHost = nil
                self.session?.focus(self)
                self.window?.makeFirstResponder(self)
            })
            host.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            appleHost = host
            session?.allowSystemSheet(true)
            NSApp.activate()
            addSubview(host)
        }
    }

    private func toggleTranslationList() {
        guard let inline else { return }
        inline.listVisible.toggle()
        if translationList == nil {
            let host = NSHostingView(rootView: InlinePairList(model: inline))
            host.sizingOptions = []
            translationList = host
            addSubview(host)
        }
        refresh()
        window?.makeFirstResponder(self)
    }

    private func positionTranslationBar(at rect: CGRect) {
        guard let bar = translationBar, let inline else { return }
        sizeLabel.isHidden = true
        let width = min(388, bounds.width - 12)
        var box = CGRect(x: min(bounds.maxX - width - 6, max(6, rect.maxX - width)),
                         y: rect.maxY + 8, width: width, height: 46)
        if box.maxY > bounds.maxY - 4 || box.intersects(toolbar.frame) {
            let above = toolbar.frame.maxY + 6
            let below = toolbar.frame.minY - box.height - 6
            if toolbar.frame.minY >= rect.maxY && above + box.height <= bounds.maxY - 4 {
                box.origin.y = above
            } else if below >= 4 && toolbar.frame.maxY <= rect.minY {
                box.origin.y = below
            } else {
                box.origin.y = min(bounds.maxY - box.height - 6, rect.maxY - box.height - 8)
                box.origin.y = max(6, box.minY)
            }
        }
        bar.frame = box
        bar.isHidden = false
        translationList?.isHidden = !inline.listVisible
        let w = min(320, bounds.width - 12)
        let x = rect.maxX + w + 10 < bounds.maxX ? rect.maxX + 6 : max(6, rect.minX - w - 6)
        let h = min(340, bounds.height - 120)
        translationList?.frame = CGRect(x: x, y: max(6, min(bounds.height - h - 6, box.minY - h - 6)), width: w, height: h)
    }

    private func endTranslation() {
        guard let inline else { return }
        inline.cancel()
        self.inline = nil
        if appleHost != nil { session?.allowSystemSheet(false) }
        appleHost?.removeFromSuperview()
        appleHost = nil
        translationList?.removeFromSuperview()
        translationList = nil
        translationBar?.removeFromSuperview()
        translationBar = nil
        toolbar.rootView.translating = false
        marks = priorMarks + marks
        erased = StrokeErasures(marks, includeMosaic: true)
        priorMarks = []
        withoutAnimation {
            translatedLayer.contents = nil
            masks.reset()
        }
        redrawMarks()
    }

    // MARK: - Keys

    // AppKit asks about key equivalents before dispatching keyDown, and can
    // ask again via NSWindow.keyDown. Never send an equivalent back to keyDown.
    // Keep capture shortcuts local even when a selection isn't ready yet.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleCaptureShortcut(event) || super.performKeyEquivalent(with: event)
    }

    private func handleCaptureShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == .command {
            switch key {
            case "c": perform(.copy)
            case "s": perform(.save)
            case "z": undo()
            default: return false
            }
            return true
        }
        guard flags.isDisjoint(with: [.command, .option, .control]) else { return false }
        if let step = widthStep(for: event) {
            if canAdjustInk { adjustInk(step) }
            return true
        }
        // Configurable capture actions have priority over the drawing keys.
        if !key.isEmpty, let feature = Feature.allCases.first(where: { $0.key == key }) {
            if !event.isARepeat && !isDraggingAnything { launch(feature) }
            return true
        }
        let next: MosaicTool
        switch key {
        case "b": next = .pen
        case "v": next = .arrow
        case "m": next = .mosaic
        case "x": next = .eraser
        default: return false
        }
        if selection != nil, !isDraggingAnything, !privacyLocked, !event.isARepeat {
            toolbarTapped(.tool(next))
        }
        return true
    }

    private var canAdjustInk: Bool {
        tool != nil && selection != nil && palette == nil && !isDraggingAnything && !privacyLocked
    }

    private func widthStep(for event: NSEvent) -> Int? {
        let key = event.charactersIgnoringModifiers
        if key == "[" || event.keyCode == 33 { return -1 }
        if key == "]" || event.keyCode == 30 { return 1 }
        return nil
    }

    private func adjustInk(_ step: Int) {
        guard let tool, step != 0 else { return }
        let settings = InkSettings.shared
        settings.setPixels(settings.pixels(for: tool) + step, for: tool)
        if let pointer { updateBrushRing(at: pointer) }
        updatePendingArrow()
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointer = overToolbar(point) ? nil : point
        guard canAdjustInk, selection?.contains(point) == true || inkBar?.frame.contains(point) == true
                || toolbar.frame.contains(point) else { return }
        adjustInk(inkWheel.step(event))
    }

    override func keyDown(with event: NSEvent) {
        if let colors = palette?.rootView.model {
            switch event.keyCode {
            case 123: colors.move(.left); return
            case 124: colors.move(.right); return
            case 125: colors.move(.down); return
            case 126: colors.move(.up); return
            case 36, 76: colors.copy(); return
            default: break
            }
        }
        switch event.keyCode {
        case 42 where inline != nil:
            inline?.compare = true
            withoutAnimation { translatedLayer.contents = inline?.source }
            return
        case 53:  // Esc
            if let palette {
                if palette.isHidden { showPalette() } else { closePalette() }
                refresh()
                return
            }
            if inline != nil { endTranslation(); refresh(); return }
            session?.complete(image: nil, scale: frozen.scale, action: nil)
            return
        case 36, 76:  // Return, Enter
            perform(.copy)
            return
        case 123, 124, 125, 126:  // Arrows nudge the selection; Shift moves 10 pt.
            guard privacyAfter == nil, var r = selection, marks.isEmpty else { return }
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1 / frozen.scale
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
        if !handleCaptureShortcut(event) { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 42, let inline {
            inline.compare = false
            withoutAnimation { translatedLayer.contents = inline.result ?? inline.draft ?? inline.source }
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - Result

    private func closePalette() {
        guard let palette else { return }
        palette.removeFromSuperview()
        self.palette = nil
        window?.makeFirstResponder(self)
        toolbar.rootView.picking = false
    }

    private func togglePalette(_ rect: CGRect) {
        if let palette {
            if palette.isHidden { showPalette() } else { closePalette() }
            return
        }
        setTool(nil)
        guard let source = renderSelection(rect) else { return }
        let host = NSHostingView(rootView: PaletteView(model: PaletteSelection(source), pick: { [weak self] in
            self?.palette?.isHidden = true
            self?.window?.makeFirstResponder(self)
        }, close: { [weak self] in self?.closePalette() }))
        host.sizingOptions = []
        palette = host
        addSubview(host)
        showPalette()
        toolbar.rootView.picking = true
    }

    private func showPalette() {
        guard let host = palette, let rect = selection else { return }
        let area = bounds.insetBy(dx: 8, dy: 8)
        let size = CGSize(width: 296, height: 100 + 32 * max(2, host.rootView.model.colors.count))
        var box = ResultLayout.frame(near: rect, size: size, within: area)
        if box.intersects(toolbar.frame) {
            let above = toolbar.frame.maxY + 8
            let below = toolbar.frame.minY - box.height - 8
            if above + box.height <= area.maxY { box.origin.y = above }
            else if below >= area.minY { box.origin.y = below }
        }
        host.frame = box
        host.isHidden = false
    }

    private func startPrivacy(_ rect: CGRect) {
        guard inline == nil, privacyTask == nil, privacyLayer.path == nil else { return }
        setTool(nil)
        guard let source = renderSelection(rect) else { return }
        privacyAfter = marks.count
        privacyStatus = "正在识别…  ⌘Z 取消"
        redrawMarks()
        refresh()
        privacyTask = Task { [weak self] in
            let result = try? await DetectionService.shared.detect(in: source)
            guard !Task.isCancelled, let self else { return }
            self.privacyTask = nil
            defer { self.refresh() }
            guard let result, !result.isEmpty else {
                self.privacyStatus = result == nil ? "识别失败 · ⌘Z 返回" : "未发现敏感信息 · ⌘Z 返回"
                return
            }
            let path = CGMutablePath()
            for suggestion in result {
                let box = suggestion.rect.integral.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
                guard !box.isEmpty else { self.privacyStatus = "位置异常 · ⌘Z 返回"; return }
                let s = self.frozen.scale
                path.addRect(CGRect(x: rect.minX + box.minX / s, y: rect.minY + box.minY / s,
                                    width: box.width / s, height: box.height / s))
            }
            self.withoutAnimation {
                self.privacyLayer.path = path
                self.masks.reset()
            }
            self.redrawMarks()
            self.privacyStatus = "已打码 \(result.count) 处，请核对"
        }
    }

    private func launch(_ feature: Feature) {
        if feature != .palette { closePalette() }
        if feature == .record && Recorder.shared.active {
            session?.cancel()
            Recorder.shared.stop()
            return
        }
        guard !isDraggingAnything else { return }
        if feature == .redact {
            guard let selection else { NSSound.beep(); return }
            startPrivacy(selection)
            return
        }
        if privacyLocked || (privacyAfter != nil && [.translate, .palette, .record, .scroll].contains(feature)) {
            NSSound.beep()
            return
        }
        if feature == .palette, let selection {
            if inline == nil || inline?.result != nil { togglePalette(selection) }
            return
        }
        if feature == .translate {
            if inline == nil { beginTranslation() }
            else { endTranslation(); refresh() }
            return
        }
        if feature == .edit {
            perform(.edit)
            return
        }
        if feature == .palette, selection == nil {
            let p = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            let x = Int(p.x * frozen.scale)
            let y = Int((bounds.height - p.y) * frozen.scale)
            if let pixel = frozen.image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) {
                copyText(Palette.samples(pixel).first?.hex ?? "")
                session?.cancel()
            }
            return
        }
        guard let rect = selection ?? (feature == .record ? bounds : nil) else {
            NSSound.beep()
            return
        }
        let region = CaptureRegion(screen: frozen.screen, rect: rect, windowID: clickedWindow)
        if feature == .record || feature == .scroll {
            session?.complete(image: frozen.image, scale: frozen.scale, action: .feature(feature, region))
        } else {
            perform(.feature(feature, region))
        }
    }

    private func perform(_ action: CaptureAction) {
        guard !isDraggingAnything else { return }
        guard !privacyLocked else { NSSound.beep(); return }
        // Never export an untranslated frame while a translation is pending or failed.
        if let inline, inline.result == nil { NSSound.beep(); return }
        // Return or E without a selection takes what is highlighted.
        if selection == nil, let hoverRect {
            selection = hoverRect
        }
        commitPendingArrow()
        guard let selection else { return }
        if case .edit = action {
            guard let clean = renderSelection(selection, withMarks: false) else { return }
            session?.complete(image: clean, marks: pixelMarks(in: selection), scale: frozen.scale, action: action)
        } else {
            guard let image = renderSelection(selection) else { return }
            session?.complete(image: image, scale: frozen.scale, action: action)
        }
    }

    private func pixelMarks(in rect: NSRect) -> [MosaicStroke] {
        let s = frozen.scale
        func px(_ p: NSPoint) -> CGPoint { CGPoint(x: (p.x - rect.minX) * s, y: (p.y - rect.minY) * s) }
        return marks.map { mark in
            MosaicStroke(tool: mark.tool, diameter: mark.diameter * s, points: mark.points.map(px),
                         effectStyle: mark.effectStyle, granularity: mark.granularity, color: mark.color)
        }
    }

    /// The selected pixels with the marks burned in, as a new image (so the full-screen capture
    /// can be freed right away).
    private func renderSelection(_ rect: NSRect, withMarks: Bool = true) -> CGImage? {
        let s = frozen.scale
        let width = Int((rect.width * s).rounded())
        let height = Int((rect.height * s).rounded())
        guard width >= 1, height >= 1,
            let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: frozen.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { return nil }
        // Same coordinates as the overlay: points, bottom-left origin.
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.interpolationQuality = .none
        if let result = inline?.result {
            ctx.draw(result, in: rect)
        } else {
            ctx.draw(frozen.image, in: bounds)
        }
        func finish() -> CGImage? {
            // Cover after all annotations, including for the clean editor base.
            if let path = privacyLayer.path {
                ctx.setShouldAntialias(false)
                ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                ctx.addPath(path)
                ctx.fillPath()
            }
            return ctx.makeImage()
        }
        guard withMarks else { return finish() }

        masks.paint(in: ctx)
        ctx.interpolationQuality = .high
        ctx.saveGState()
        ctx.scaleBy(x: 1 / s, y: 1 / s)
        for i in marks.indices where marks[i].isAnnotation {
            MosaicRenderer.drawAnnotation(marks[i], into: ctx, scale: s, visible: erased[i])
        }
        ctx.restoreGState()
        return finish()
    }
}

/// Draws only; clicks go to the overlay view underneath.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// "1280 × 720" above the selection.
final class CaptureSizeLabel: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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

private final class CaptureInkBar: NSHostingView<CaptureInkControls> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func rightMouseDown(with event: NSEvent) {}
}

final class CaptureToolbar: NSHostingView<CaptureStrip> {
    enum Item: Hashable {
        case tool(MosaicTool)
        case feature(Feature)
        case undo, save, edit, cancel, copy
    }
    var selectedTool: MosaicTool? { didSet { if oldValue != selectedTool { rootView.selected = selectedTool } } }
    var canUndo = false { didSet { if oldValue != canUndo { rootView.canUndo = canUndo } } }

    convenience init(availableWidth: CGFloat, onTap: @escaping (Item) -> Void) {
        self.init(rootView: CaptureStrip(availableWidth: availableWidth, tap: onTap))
        setFrameSize(fittingSize)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    /// Tooltips from NSHelpManager can appear behind a screen-saver level panel.
    /// Keep this label inside the overlay, away from the active hit region.
    private let hint = CaptureSizeLabel()
    private var hintTask: Task<Void, Never>?

    func track(_ point: NSPoint?) {
        let hit = point.flatMap { location in
            rootView.hover.targets.first { $0.value.frame.contains(location) }
        }
        let hover = rootView.hover
        guard hover.item != hit?.key else { return }
        hover.item = hit?.key
        hintTask?.cancel()
        hintTask = nil
        hint.removeFromSuperview()
        guard let hit else { return }
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard let self, !Task.isCancelled, !isHidden, let host = superview,
                NSEvent.pressedMouseButtons == 0 else { return }
            hint.text = hit.key == .undo && !canUndo ? "暂无可撤销的标注" : hit.value.label
            hint.sizeToFit()
            let x = frame.minX + hit.value.frame.midX - hint.frame.width / 2
            let left = min(max(4, x), host.bounds.width - hint.frame.width - 4)
            let row = host.subviews.first { $0 is CaptureInkBar && !$0.isHidden }?.frame
            let dy = hint.frame.height + 6
            var ys = [frame.minY - dy, frame.maxY + 6]
            if let row { ys += [row.minY - dy, row.maxY + 6] }
            let frames = ys.map { CGRect(x: left, y: $0, width: hint.frame.width, height: hint.frame.height) }
            guard let free = frames.first(where: {
                host.bounds.contains($0) && !$0.intersects(frame) && row?.intersects($0) != true
            }) else { return }
            hint.setFrameOrigin(free.origin)
            host.addSubview(hint)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        track(convert(event.locationInWindow, from: nil))
        NSCursor.arrow.set()
    }

    override func viewDidHide() {
        track(nil)
        super.viewDidHide()
    }
    override func rightMouseDown(with event: NSEvent) {}
}

// The capture panel deliberately leaves the previous app active. Track the
// actual SwiftUI hit frames with AppKit so hover works even when inactive.
@MainActor final class CaptureHover: ObservableObject {
    struct Target {
        let frame: CGRect
        let label: String
    }
    var targets: [CaptureToolbar.Item: Target] = [:]
    @Published var item: CaptureToolbar.Item?
}

struct CaptureStrip: View {
    @ObservedObject var hover = CaptureHover()
    var selected: MosaicTool?
    var translating = false
    var protected = false
    var locked = false
    var picking = false
    var canUndo = false
    let availableWidth: CGFloat
    let tap: (CaptureToolbar.Item) -> Void
    @ObservedObject var recorder = Recorder.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // All 16 actions use the same hit rectangle, including the gaps around symbols.
    private var side: CGFloat { min(36, floor((availableWidth - 48) / 16)) }
    private var separator: some View {
        Divider().frame(height: 18).padding(.horizontal, 6)
    }

    var body: some View {
        HStack(spacing: 0) {
            button(.tool(.pen), "pencil", "画笔", "B · 滚轮调粗细")
            button(.tool(.arrow), "arrow.up.right", "箭头", "V · 滚轮调粗细 · Shift 切换弧度")
            button(.tool(.mosaic), "checkerboard.rectangle", "打码笔", "M · 滚轮调粗细")
            button(.tool(.eraser), "eraser", "橡皮擦", "X · 滚轮调粗细")
            button(.undo, "arrow.uturn.backward", "撤销", "⌘Z").disabled(!canUndo)
            separator
            ForEach(Feature.allCases.filter { $0 != .edit }, id: \.self) { feature in
                let stop = feature == .record && recorder.active
                button(.feature(feature), stop ? "stop.circle.fill" : feature.icon,
                       stop ? "结束录屏" : feature.title, feature.key.uppercased(), stopping: stop)
            }
            separator
            button(.save, "square.and.arrow.down", "保存", "⌘S")
            button(.edit, Feature.edit.icon, Feature.edit.title, Feature.edit.key.uppercased())
            button(.cancel, "xmark", "取消", "Esc")
            button(.copy, "checkmark", "复制", "↩")
        }
        .padding(5)
        .coordinateSpace(name: "captureStrip")
        .environment(\.controlActiveState, .active)
        .background {
            Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.34))
        }
        .floatingGlassCapsule()
        .fixedSize()
    }

    // Balance symbol ink in a shared hit area. SF Symbols align to a text
    // baseline, which leaves the heavy lower edge of the save tray too low.
    private func symbolOffset(_ item: CaptureToolbar.Item) -> CGFloat {
        switch item {
        case .save: -1.5
        case .tool(.pen), .feature(.record), .feature(.palette): -0.5
        default: 0
        }
    }

    private func disabled(_ item: CaptureToolbar.Item) -> Bool {
        switch item {
        case .undo, .cancel: false
        case .feature(.record) where recorder.active: false
        case .feature(.redact): translating || (protected && !locked)
        case .feature(.palette), .feature(.record), .feature(.scroll), .feature(.translate): protected
        default: locked
        }
    }

    private func button(_ item: CaptureToolbar.Item, _ icon: String, _ label: String, _ shortcut: String,
                        stopping: Bool = false) -> some View {
        let active = (protected && item == .feature(.redact)) || (picking && item == .feature(.palette))
            || (translating && item == .feature(.translate)) || (selected.map { item == .tool($0) } ?? false)
        return Button { tap(item) } label: {
            Image(systemName: icon)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: min(16, side * 0.48), weight: .medium))
                .offset(y: symbolOffset(item))
        }
        .buttonStyle(ToolButtonStyle(selected: active, primary: item == .copy, stopping: stopping,
                                        side: side, hovering: hover.item == item))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("captureStrip")) } action: { frame in
            hover.targets[item] = .init(frame: frame, label: shortcut.isEmpty ? label : "\(label)   \(shortcut)")
        }
        .disabled(disabled(item))
        .accessibilityLabel(label)
        .accessibilityHint(shortcut.isEmpty ? "" : "快捷键 \(shortcut)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

final class CaptureLoupe: NSView {
    private var sample: CGImage?
    private var hex = ""
    private var lastPoint = CGPoint(x: -1, y: -1)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func update(at p: CGPoint, source: FrozenScreen, in bounds: CGRect) {
        let point = CGPoint(x: floor(p.x * source.scale), y: floor((bounds.height - p.y) * source.scale))
        guard point != lastPoint || isHidden else { return }
        lastPoint = point
        let patch = CGRect(x: point.x - 7, y: point.y - 7, width: 15, height: 15)
        guard let pixels = source.image.cropping(to: patch),
            let center = source.image.cropping(to: CGRect(origin: point, size: CGSize(width: 1, height: 1))),
            let color = Palette.samples(center).first
        else {
            isHidden = true
            return
        }
        sample = pixels
        hex = color.hex
        frame = CGRect(
            x: p.x + 148 < bounds.width ? p.x + 20 : p.x - 144, y: p.y > 175 ? p.y - 166 : p.y + 18, width: 124,
            height: 148)
        isHidden = false
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let sample, let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.black.withAlphaComponent(0.84).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
        context.interpolationQuality = .none
        let x = 58 - min(7, lastPoint.x) * 8
        let y = 80 - (CGFloat(sample.height) - 1 - min(7, lastPoint.y)) * 8
        context.draw(
            sample, in: CGRect(x: x, y: y, width: CGFloat(sample.width) * 8, height: CGFloat(sample.height) * 8))
        context.setLineWidth(2)
        context.setStrokeColor(NSColor.white.cgColor)
        context.stroke(CGRect(x: 57, y: 79, width: 10, height: 10))
        context.setStrokeColor(NSColor.black.cgColor)
        context.stroke(CGRect(x: 55, y: 77, width: 14, height: 14))
        ("C  " + hex as NSString).draw(
            at: CGPoint(x: 19, y: 5),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white,
            ])
    }
}

struct SpanningPreview: View {
    let image: CGImage
    let scale: CGFloat
    @State private var tool: Feature?
    @State private var palette: PaletteSelection?
    @State private var output: CGImage?
    @State private var draft: CGImage?
    @State private var translation: InlineTranslation?
    @State private var note = ""
    @State private var compare = false

    private func clear() {
        translation?.cancel()
        translation = nil
        note = ""
        output = nil
        draft = nil
        compare = false
        tool = nil
        palette = nil
    }

    var body: some View {
        VStack {
            Image(decorative: compare && tool == .translate ? image : output ?? draft ?? image, scale: scale)
                .resizable().scaledToFit()
                .overlay {
                    if let palette {
                        GeometryReader { box in
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture { p in
                                    palette.sample(x: p.x / max(1, box.size.width), y: p.y / max(1, box.size.height))
                                }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if tool == .ocr || palette != nil {
                        ImageToolPanel(image: image, scale: scale, palette: palette, close: clear)
                            .id(tool).padding(8)
                    }
                }
            if let translation {
                EditorTranslationBar(model: translation, compare: compare, close: clear)
            }
            HStack {
                if tool == .redact {
                    Text(note)
                    Button("撤销打码", action: clear).keyboardShortcut("z")
                } else if tool != .translate {
                    ForEach([Feature.redact, .ocr, .translate, .palette], id: \.self) { f in
                        Button {
                            if f == .palette, palette?.picking == true { palette?.picking = false; return }
                            if tool == f { clear(); return }
                            clear()
                            tool = f
                            if f == .palette { palette = PaletteSelection(image) }
                            if f == .translate {
                                let model = InlineTranslation(image: image) {
                                    draft = nil
                                    output = $0
                                }
                                model.showDraft = { draft = $0 }
                                translation = model
                                model.start()
                            }
                        } label: {
                            Label(f.title, systemImage: f.icon)
                        }.labelStyle(.iconOnly).buttonStyle(ToolButtonStyle(selected: tool == f)).help(f.title)
                    }
                }
                Group {
                    Button("贴图", systemImage: Feature.pin.icon) {
                        Feature.pin.open(output ?? image, scale: scale)
                    }.labelStyle(.iconOnly)
                    OutputButtons(scale: scale) { output ?? image }
                }.disabled((tool == .translate || tool == .redact) && output == nil)
            }.padding(10).floatingGlassCapsule()
        }.padding()
        .overlay {
            if let palette, palette.picking {
                Button("返回取色面板") { palette.picking = false }
                    .keyboardShortcut(.cancelAction).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onDisappear { translation?.cancel() }
        .onKeyPress("\\", phases: [.down, .up]) { press in
            guard tool == .translate else { return .ignored }
            compare = press.phase == .down
            return .handled
        }
        .task(id: tool) {
            guard tool == .redact else { return }
            note = "正在识别…"
            let items = try? await DetectionService.shared.detect(in: image)
            guard !Task.isCancelled else { return }
            guard let items, !items.isEmpty else {
                note = items == nil ? "识别失败" : "未发现敏感信息"
                return
            }
            output = Raster.make(image.width, image.height) { ctx in
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                for item in items { ctx.fill(item.rect.integral) }
            }
            note = output == nil ? "图片过大" : "已打码 \(items.count) 处，请核对"
        }
    }
}
