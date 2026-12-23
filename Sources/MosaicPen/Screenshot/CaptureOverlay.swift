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
    typealias Finish = (_ image: CGImage?, _ marks: [CapturePixelMark], _ scale: CGFloat, _ action: CaptureAction?)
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
        let dx = b.x - a.x
        let dy = b.y - a.y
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
            path.addLine(to: first)  // a click leaves a dot
        } else {
            for p in points.dropFirst() { path.addLine(to: p) }
        }
        return path
    }

    /// Shaft (to stroke) and head (to fill) of an arrow.
    static func arrowParts(from a: NSPoint, to b: NSPoint, width: CGFloat = arrowWidth) -> (
        shaft: CGPath, head: CGPath
    ) {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let length = max(0.001, hypot(dx, dy))
        let ux = dx / length
        let uy = dy / length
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
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { return nil }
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
    private var clickedWindow: CGWindowID?
    private var selection: NSRect? {
        didSet {
            if selection != oldValue {
                clickedWindow = nil
                if inline != nil { endTranslation() }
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
    private var priorMarks: [CaptureMark] = []
    private var priorHistory: [[CaptureMark]] = []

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
            let base = inline?.result ?? inline?.source ?? frozen.image
            mosaicImageStorage = CaptureInk.pixellate(base, block: CaptureInk.mosaicBlock * frozen.scale)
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
    private let loupe = CaptureLoupe()
    private let sizeLabel = CaptureSizeLabel()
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
        privacyLayer.fillColor = CGColor(gray: 0, alpha: 1)
        for sub in [mosaicLayer, inkLayer, headLayer, previewInk, previewHead, privacyLayer] {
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
        for sub in [imageLayer, translatedLayer, marksLayer, dimLayer, borderLayer, handleLayer] {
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
                imageLayer, marksLayer, mosaicLayer, mosaicMask, inkLayer, headLayer, previewInk, previewHead,
                privacyLayer, marksClip,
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

    private func addMark(_ mark: CaptureMark) {
        history.append(marks)
        marks.append(mark)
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
            if inline != nil, let selection {
                mosaicLayer.frame = selection
                mosaicMask.frame = bounds.offsetBy(dx: -selection.minX, dy: -selection.minY)
            } else {
                mosaicLayer.frame = bounds
                mosaicMask.frame = bounds
            }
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
        toolbar.canUndo = privacyAfter != nil || inline != nil || !history.isEmpty || pendingArrow != nil || arrowStart != nil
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
            marksClip.path = selection.map { CGPath(rect: $0, transform: nil) }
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
        } else {
            translationBar?.isHidden = true
            translationList?.isHidden = true
            toolbar.isHidden = true
        }

        // Toolbar moved above the selection: the size goes inside its top-left corner instead.
        if let shown, !toolbar.isHidden, !sizeLabel.isHidden,
            toolbar.frame.insetBy(dx: -2, dy: -2).intersects(sizeLabel.frame)
        {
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

    private func setTool(_ t: CaptureTool?) {
        commitPendingArrow()
        arrowStart = nil
        tool = t
        redrawMarks()
        refresh()
        if let window { updateCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
    }

    private func commitPendingArrow() {
        if let (a, b) = pendingArrow {
            addMark(.arrow(from: a, to: b))
            pendingArrow = nil
        }
    }

    private func undo() {
        // The eraser reserves an undo slot on mouse-down until mouse-up.
        guard !isDraggingAnything else { return }
        if pendingArrow != nil {
            pendingArrow = nil
        } else if arrowStart != nil {
            arrowStart = nil
        } else if let depth = privacyAfter, history.count <= depth {
            privacyTask?.cancel()
            privacyTask = nil
            privacyStatus = nil
            privacyAfter = nil
            withoutAnimation { privacyLayer.path = nil }
            refresh()
        } else if let previous = history.popLast() {
            marks = previous
        } else if inline != nil {
            endTranslation()
            refresh()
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
        toolbar.track(nil)
        if selection == nil {
            hoverRect = nil
            refresh()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        session?.focus(self)
        if overToolbar(p) {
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
            redrawMarks()
        }
        updateCursor(at: p)
    }

    private func overToolbar(_ point: NSPoint) -> Bool {
        [toolbar, translationBar, translationList, palette].contains {
            guard let view = $0, !view.isHidden else { return false }
            return view.frame.contains(point)
        }
    }

    private func updateCursor(at p: NSPoint) {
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
        guard !overToolbar(p) else { return }
        if palette != nil { closePalette(); refresh(); return }
        guard !privacyLocked else { return }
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
        switch drag {
        case .erasing:
            // Nothing was wiped: this drag is not an undo step.
            if !erasedInDrag { _ = history.popLast() }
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
        if pendingArrow != nil {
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
        priorHistory = history
        marks = []
        history = []
        let model = InlineTranslation(image: source) { [weak self] output in
            guard let self, let inline = self.inline else { return }
            self.translationList?.isHidden = true
            self.withoutAnimation {
                self.translatedLayer.contents = inline.compare ? inline.source : (output ?? inline.source)
                self.mosaicImageStorage = nil
                self.mosaicLayer.contents = nil
            }
            self.redrawMarks()
            self.window?.makeFirstResponder(self)
        }
        model.showDraft = { [weak self, weak model] image in
            guard let self, let model, self.inline === model, !model.compare else { return }
            self.withoutAnimation { self.translatedLayer.contents = image ?? model.source }
        }
        inline = model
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
        history = priorHistory + history.map { priorMarks + $0 }
        priorMarks = []
        priorHistory = []
        withoutAnimation {
            translatedLayer.contents = nil
            mosaicLayer.contents = nil
        }
        mosaicImageStorage = nil
        redrawMarks()
    }

    // MARK: - Keys

    /// ⌘ shortcuts reach the app's menus before keyDown. The editor's menu has ⌘C (复制结果),
    /// ⌘S (导出) and ⌘Z (撤销) too, and would act on the editor's picture instead of this
    /// capture, so the overlay takes them first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // A foreground editor can also register single-letter menu commands.
        // Consume the screenshot shortcuts before AppKit looks in that menu.
        if flags.isEmpty, let letter = event.charactersIgnoringModifiers?.lowercased(),
           Feature.allCases.contains(where: { $0.key == letter }) {
            if !event.isARepeat { keyDown(with: event) }
            return true
        }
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
            if palette != nil { closePalette(); refresh(); return }
            if inline != nil { endTranslation(); refresh(); return }
            session?.complete(image: nil, scale: frozen.scale, action: nil)
            return
        case 36, 76:  // Return, Enter
            perform(.copy)
            return
        case 123, 124, 125, 126:  // Arrows nudge the selection; Shift moves 10 pt.
            guard privacyAfter == nil, var r = selection, marks.isEmpty else { return }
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
            case "c":
                perform(.copy)
                return
            case "s":
                perform(.save)
                return
            case "z":
                undo()
                return
            default: break
            }
        } else if let feature = Feature.allCases.first(where: { $0.key == chars }) {
            launch(feature)
            return
        } else if selection != nil {
            switch chars {
            case "b":
                setTool(tool == .pen ? nil : .pen)
                return
            case "v":
                setTool(tool == .arrow ? nil : .arrow)
                return
            case "m":
                setTool(tool == .mosaic ? nil : .mosaic)
                return
            case "x":
                setTool(tool == .eraser ? nil : .eraser)
                return
            default: break
            }
        }
        super.keyDown(with: event)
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
        if palette != nil { closePalette(); return }
        setTool(nil)
        guard let source = renderSelection(rect) else { return }
        let host = NSHostingView(rootView: PaletteView(model: PaletteSelection(source)) { [weak self] in
            self?.closePalette()
        })
        host.sizingOptions = []
        let area = bounds.insetBy(dx: 8, dy: 8)
        let size = CGSize(width: 296, height: 306)
        var box = ResultLayout.frame(near: rect, size: size, within: area)
        if box.intersects(toolbar.frame) {
            let above = toolbar.frame.maxY + 8
            let below = toolbar.frame.minY - box.height - 8
            if above + box.height <= area.maxY { box.origin.y = above }
            else if below >= area.minY { box.origin.y = below }
        }
        host.frame = box
        addSubview(host)
        palette = host
        toolbar.rootView.picking = true
    }

    private func startPrivacy(_ rect: CGRect) {
        guard inline == nil, privacyTask == nil, privacyLayer.path == nil else { return }
        setTool(nil)
        guard let source = renderSelection(rect) else { return }
        privacyAfter = history.count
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
            self.withoutAnimation { self.privacyLayer.path = path }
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

    private func pixelMarks(in rect: NSRect) -> [CapturePixelMark] {
        let s = frozen.scale
        func px(_ p: NSPoint) -> CGPoint { CGPoint(x: (p.x - rect.minX) * s, y: (p.y - rect.minY) * s) }
        return marks.map { mark in
            switch mark {
            case .pen(let pts): CapturePixelMark(kind: .pen, points: pts.map(px), width: CaptureInk.penWidth * s)
            case .arrow(let a, let b):
                CapturePixelMark(kind: .arrow, points: [px(a), px(b)], width: CaptureInk.arrowWidth * s)
            case .mosaic(let pts):
                CapturePixelMark(kind: .mosaic, points: pts.map(px), width: CaptureInk.mosaicWidth * s)
            }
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
            ctx.draw(mosaicImage, in: inline == nil ? bounds : rect)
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

final class CaptureToolbar: NSHostingView<CaptureStrip> {
    enum Item: Hashable {
        case tool(CaptureTool)
        case feature(Feature)
        case undo, save, edit, cancel, copy
    }
    var selectedTool: CaptureTool? { didSet { if oldValue != selectedTool { rootView.selected = selectedTool } } }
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
            let below = frame.minY - hint.frame.height - 6
            let y = below > 4 ? below : frame.maxY + 6
            hint.setFrameOrigin(NSPoint(
                x: min(max(4, x), host.bounds.width - hint.frame.width - 4), y: y))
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
    var selected: CaptureTool?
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
            button(.tool(.pen), "pencil", "画笔", "B")
            button(.tool(.arrow), "arrow.up.right", "箭头", "V")
            button(.tool(.mosaic), "checkerboard.rectangle", "马赛克", "M")
            button(.tool(.eraser), "eraser", "橡皮擦", "X")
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
            hover.targets[item] = .init(frame: frame, label: "\(label)   \(shortcut)")
        }
        .disabled(disabled(item))
        .accessibilityLabel(label)
        .accessibilityHint("快捷键 \(shortcut)")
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
            HStack {
                Image(decorative: compare && tool == .translate ? image : output ?? draft ?? image, scale: scale)
                    .resizable().scaledToFit()
                if tool == .ocr {
                    ReadingView(image: image, scale: scale, close: clear).frame(width: 336)
                } else if let palette {
                    PaletteView(model: palette, close: clear).frame(width: 304)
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
