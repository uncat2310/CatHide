import AppKit
import CoreGraphics
import MosaicCore
import SwiftUI

struct MosaicCanvasView: NSViewRepresentable {
    var state: MosaicDocumentState
    @Binding var currentFitScale: CGFloat
    @Binding var isReading: Bool
    var sampler: PaletteSelection? = nil

    @MainActor
    final class Coordinator {
        var onFitScaleChanged: (CGFloat, Bool) -> Void

        init(onFitScaleChanged: @escaping (CGFloat, Bool) -> Void) {
            self.onFitScaleChanged = onFitScaleChanged
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator { fitScale, reading in
            DispatchQueue.main.async {
                isReading = reading
                if abs(currentFitScale - fitScale) > 0.001 {
                    currentFitScale = fitScale
                }
            }
        }
    }

    func makeNSView(context: Context) -> CanvasInteractiveView {
        let view = CanvasInteractiveView(state: state)
        view.onFitScaleChanged = context.coordinator.onFitScaleChanged
        return view
    }

    func updateNSView(_ nsView: CanvasInteractiveView, context: Context) {
        nsView.state = state
        nsView.sampler = sampler
        nsView.onFitScaleChanged = context.coordinator.onFitScaleChanged
        nsView.syncStateIfNeeded()
    }
}

@MainActor
final class CanvasInteractiveView: NSView {
    private enum CursorKind {
        case arrow
        case horizontalResize, verticalResize
        case crosshair
        case openHand
        case closedHand
        case pointingHand
    }

    var state: MosaicDocumentState
    var onFitScaleChanged: ((CGFloat, Bool) -> Void)?

    weak var sampler: PaletteSelection? {
        didSet {
            guard oldValue !== sampler else { return }
            needsDisplay = true
            updateCursorIfNeeded(for: hoverPoint)
        }
    }
    private var tiles: ImageTiles?
    private var lastStrokeCount = -1
    private var reportedScale: CGFloat = -1
    private var reportedReading = false
    private var lastImageIdentifier: ObjectIdentifier?
    private var lastItemID: UUID?
    private var lastMaskRevision: Int = -1
    private var lastZoomMode: ZoomMode = .fit
    private var lastTool: MosaicTool = .mosaic
    private var lastBrushSize: CGFloat = 36
    private var lastMultiImageMode: Bool = false
    private var lastIsCropping: Bool = false
    private var lastCropRect: NormalizedCropRect = .full
    private var lastDraftCropRect: NormalizedCropRect = .full
    private var lastTranslation: CGImage?
    private var lastIsComparingOriginal: Bool = false

    private var activeStroke: MosaicStroke?
    private var arrowGesture: ArrowGesture?
    private var activeSelectionStartPixel: CGPoint?
    private var activeSelectionRectPixel: CGRect?
    private let cropScroller = CropScroller()
    private var beforeCropPan: CGSize = .zero
    private var activeCropHandle: CropDragHandle? {
        didSet { if activeCropHandle == nil { cropScroller.stop() } }
    }
    private var cropDragStartLocation: CGPoint = .zero
    private var cropDragStartRect: NormalizedCropRect = .full
    private var hoverPoint: CGPoint?
    private var previousHoverPoint: CGPoint?
    private var isSpacePressed = false
    private var isPanning = false
    private var panDragLastLocation: CGPoint = .zero
    private var panOffset: CGSize = .zero
    private var trackingAreaRef: NSTrackingArea?
    private var currentCursorKind: CursorKind = .arrow
    private var wasOverControls = false
    private var hoveredSuggestionID: Int?

    private static let checkerboardColor: NSColor = {
        let tileSize: CGFloat = 16
        let half = tileSize / 2
        let image = NSImage(size: NSSize(width: tileSize, height: tileSize))
        image.lockFocus()
        NSColor(white: 0.94, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: tileSize, height: tileSize).fill()
        NSColor(white: 0.86, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: half, height: half).fill()
        NSRect(x: half, y: half, width: half, height: half).fill()
        image.unlockFocus()
        return NSColor(patternImage: image)
    }()

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    init(state: MosaicDocumentState) {
        self.state = state
        super.init(frame: .zero)
        clipsToBounds = true
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { resetPointer(); return }
        center.addObserver(self, selector: #selector(resetPointer), name: NSWindow.didResignKeyNotification, object: window)
        focusCanvas()
    }

    private func discardGesture() {
        activeStroke = nil
        arrowGesture = nil
        activeSelectionStartPixel = nil
        activeSelectionRectPixel = nil
        activeCropHandle = nil
        isPanning = false
    }

    @objc private func resetPointer() {
        discardGesture()
        isSpacePressed = false
        state.isComparingOriginal = false
        clearHoverCursor()
        needsDisplay = true
    }

    private func focusCanvas() {
        DispatchQueue.main.async { [weak self] in
            // The preview may still have the keyboard. Preparing this window’s
            // responder does not activate it or take focus from the preview.
            guard let self, let window = self.window, window.firstResponder !== self,
                  !self.state.isEditingTextInput, !(window.firstResponder is NSTextView) else { return }
            if !window.isKeyWindow, let responder = window.firstResponder,
               responder !== window, responder !== window.contentView { return }
            window.makeFirstResponder(self)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // The image extends under a transparent title bar. Only track the part
        // AppKit leaves available for editing, including after a toolbar resize.
        let editable = window.map { convert($0.contentLayoutRect, from: nil).intersection(visibleRect) } ?? visibleRect
        if let existing = trackingAreaRef, existing.rect == editable { return }
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        trackingAreaRef = nil
        if let hoverPoint, !editable.contains(hoverPoint) { clearHoverCursor() }
        guard !editable.isEmpty else { return }
        let area = NSTrackingArea(
            rect: editable,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldScale = effectiveDisplayScale()
        let readingWidth = readingScale.map { abs($0 - oldScale) < 0.00001 } ?? false
        let oldRect = currentImageRect()
        let drawHeight = openViewportSize.height
        let atBottom = abs(oldRect.minY - bottomOverlayInset) < 26
        let topRow = (oldRect.maxY - bottomOverlayInset - drawHeight + 14) / max(0.0001, oldScale)
        super.setFrameSize(newSize)
        if state.zoomMode != .fit, let original = state.originalImage {
            let visible = activeVisiblePixelRect(for: original)
            // Scrolling at reading width isn't a manual zoom. Follow changes in width
            // without losing the current row or hiding the edge grips.
            if readingWidth, let next = readingScale {
                panOffset = fitOffset
                panOffset.height = atBottom ? (visible.height * next - openViewportSize.height) / 2 + 14 :
                    (openViewportSize.height - visible.height * next) / 2 - 14 + topRow * next
                if next != oldScale {
                    lastZoomMode = .custom(next)
                    state.zoomMode = lastZoomMode
                }
            }
            let scale = effectiveDisplayScale()
            panOffset = clampedPanOffset(
                panOffset,
                imageSize: CGSize(width: visible.width * scale, height: visible.height * scale)
            )
        }
        reportFitScale()
    }

    func syncStateIfNeeded() {
        guard let original = state.originalImage else {
            let hadContent = tiles != nil
            tiles = nil
            lastStrokeCount = -1
            discardGesture()
            lastImageIdentifier = nil
            lastItemID = nil
            lastTranslation = nil
            lastMaskRevision = -1
            if hadContent {
                needsDisplay = true
            }
            return
        }

        let currentID = ObjectIdentifier(original)
        let itemID = state.currentItem?.id
        let imageChanged = currentID != lastImageIdentifier || itemID != lastItemID
        let revisionChanged = state.maskRevision != lastMaskRevision || state.strokes.count != lastStrokeCount
        let zoomChanged = state.zoomMode != lastZoomMode
        let toolChanged = state.tool != lastTool
        let brushChanged = state.brushSize != lastBrushSize
        let multiImageChanged = state.isMultiImageMode != lastMultiImageMode
        let croppingChanged = state.isCropping != lastIsCropping
        let cropChanged = state.cropRect != lastCropRect
        let draftCropChanged = state.draftCropRect != lastDraftCropRect
        let compareChanged = state.isComparingOriginal != lastIsComparingOriginal || lastTranslation !== state.displayedTranslation
        lastTranslation = state.displayedTranslation

        if croppingChanged || imageChanged { focusCanvas() }
        if croppingChanged || toolChanged || imageChanged {
            discardGesture()
        }

        let visible = activeVisiblePixelRect(for: original)
        if croppingChanged && state.isCropping { beforeCropPan = panOffset }
        if croppingChanged && !state.isCropping && state.zoomMode != .fit && !cropChanged {
            panOffset = beforeCropPan
        } else if imageChanged || state.zoomMode == .fit || cropChanged {
            panOffset = fitOffset
        } else if zoomChanged || multiImageChanged {
            let scale = effectiveDisplayScale()
            let oldScale: CGFloat
            switch lastZoomMode {
            case .fit: oldScale = currentFitDisplayScale()
            case .custom(let value): oldScale = value
            }
            panOffset = CanvasNavigationMath.zoomOffset(
                panOffset, oldScale: oldScale, newScale: scale,
                image: visible.size, viewport: openViewportSize
            )
        }

        if imageChanged || revisionChanged || tiles == nil {
            tiles = ImageTiles(original: original, strokes: state.displayStrokes,
                               style: state.effectStyle, granularity: state.granularity)
            lastImageIdentifier = currentID
            lastItemID = itemID
            lastMaskRevision = state.maskRevision
            lastStrokeCount = state.strokes.count
        }

        lastZoomMode = state.zoomMode
        lastTool = state.tool
        lastBrushSize = state.brushSize
        lastMultiImageMode = state.isMultiImageMode
        lastIsCropping = state.isCropping
        lastCropRect = state.cropRect
        lastDraftCropRect = state.draftCropRect
        lastIsComparingOriginal = state.isComparingOriginal

        let overControls = state.isPointerOverFloatingControls
        if overControls {
            clearHoverCursor()
        } else if wasOverControls, let window, window.isKeyWindow {
            // AppKit can deliver the last mouse move before SwiftUI ends the
            // toolbar hover. Restore the brush even if the pointer stops there.
            handlePointerMove(atWindowPoint: window.mouseLocationOutsideOfEventStream)
        }
        wasOverControls = overControls

        reportFitScale()

        if imageChanged || revisionChanged || zoomChanged || toolChanged
            || brushChanged || multiImageChanged || croppingChanged || cropChanged
            || draftCropChanged || compareChanged {
            needsDisplay = true
        }
    }

    private func isPointerOnCanvas(atWindowPoint windowPoint: CGPoint) -> Bool {
        guard !state.isPointerOverFloatingControls,
              let window, window.contentLayoutRect.contains(windowPoint),
              let contentView = window.contentView else {
            return false
        }
        let hit = contentView.hitTest(windowPoint)
        return hit === self || (hit?.isDescendant(of: self) ?? false)
    }

    private func clearHoverCursor() {
        if hoveredSuggestionID != nil {
            hoveredSuggestionID = nil
            needsDisplay = true
        }
        guard hoverPoint != nil || currentCursorKind != .arrow else { return }
        previousHoverPoint = hoverPoint
        hoverPoint = nil
        updateCursorIfNeeded(for: nil)
        let dirty = brushCursorDirtyRect(at: previousHoverPoint, displayScale: effectiveDisplayScale())
        if !dirty.isNull {
            setNeedsDisplay(dirty)
        }
    }

    private func reportFitScale() {
        let scale = currentFitDisplayScale()
        let reading = readingScale != nil
        guard abs(reportedScale - scale) > 0.001 || reportedReading != reading else { return }
        reportedScale = scale
        reportedReading = reading
        onFitScaleChanged?(scale, reading)
    }

    private let topOverlayInset: CGFloat = 54
    private var bottomOverlayInset: CGFloat {
        (state.isMultiImageMode && !state.isCropping) ? 168 : 74
    }

    private var openViewportSize: CGSize {
        CGSize(
            width: bounds.width,
            height: max(80, bounds.height - topOverlayInset - bottomOverlayInset)
        )
    }

    private func activeVisiblePixelRect(for original: CGImage) -> CGRect {
        if state.isCropping || state.cropRect.isFull {
            return CGRect(x: 0, y: 0, width: original.width, height: original.height)
        }
        return state.cropRect.pixelRect(width: original.width, height: original.height)
    }

    private var readingScale: CGFloat? {
        guard let original = state.originalImage, state.currentPDFPage == nil else { return nil }
        return CanvasNavigationMath.readingScale(
            image: activeVisiblePixelRect(for: original).size, viewport: openViewportSize,
            isScrollCapture: state.currentItem?.isScrollCapture == true && state.rotationQuarterTurns.isMultiple(of: 2))
    }

    private var fitOffset: CGSize {
        guard let scale = readingScale, let original = state.originalImage else { return .zero }
        let height = activeVisiblePixelRect(for: original).height * scale
        let top = (openViewportSize.height - height) / 2 - 14
        if state.isCropping, !state.cropRect.isFull {
            let start = (1 - state.cropRect.y - state.cropRect.height) * height
            return CGSize(width: 0, height: min(-top, top + start))
        }
        return CGSize(width: 0, height: top)
    }

    private func brushDiameter(at scale: CGFloat) -> CGFloat {
        if state.tool == .eraser { return state.brushSize }
        return readingScale == nil ? state.brushDiameterInOriginalPixels : state.brushSize / max(scale, 0.001)
    }

    private func currentFitDisplayScale() -> CGFloat {
        if let readingScale { return readingScale }
        guard let original = state.originalImage, bounds.width > 0, bounds.height > 0 else {
            return 1.0
        }
        let availW = max(80, openViewportSize.width - 48)
        let availH = max(80, openViewportSize.height - 28)
        let visible = activeVisiblePixelRect(for: original)
        return min(availW / max(1, visible.width), availH / max(1, visible.height), 2.0)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func effectiveDisplayScale() -> CGFloat {
        switch state.zoomMode {
        case .fit:
            return currentFitDisplayScale()
        case .custom(let zoom):
            return zoom
        }
    }

    private func clampedPanOffset(_ offset: CGSize, imageSize: CGSize) -> CGSize {
        CanvasNavigationMath.clampPanOffset(offset, imageSize: imageSize, viewportSize: openViewportSize)
    }

    private func currentImageRect() -> CGRect {
        guard let original = state.originalImage else { return .zero }
        let scale = effectiveDisplayScale()
        let visible = activeVisiblePixelRect(for: original)
        let width = visible.width * scale
        let height = visible.height * scale
        let effectivePan = state.zoomMode == .fit
            ? fitOffset
            : clampedPanOffset(panOffset, imageSize: CGSize(width: width, height: height))
        let originX = (openViewportSize.width - width) / 2.0 + effectivePan.width
        let originY = bottomOverlayInset + (openViewportSize.height - height) / 2.0 + effectivePan.height
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    private func fullImageDrawRect(visibleImageRect: CGRect, visiblePixelRect: CGRect, scale: CGFloat) -> CGRect {
        guard let original = state.originalImage else { return visibleImageRect }
        return CGRect(
            x: visibleImageRect.minX - visiblePixelRect.minX * scale,
            y: visibleImageRect.minY - visiblePixelRect.minY * scale,
            width: CGFloat(original.width) * scale,
            height: CGFloat(original.height) * scale
        )
    }

    private func viewPointToOriginalPixel(_ point: CGPoint, imageRect: CGRect, displayScale: CGFloat) -> CGPoint {
        guard displayScale > 0, let original = state.originalImage else { return .zero }
        let visible = activeVisiblePixelRect(for: original)
        return CGPoint(
            x: visible.minX + (point.x - imageRect.minX) / displayScale,
            y: visible.minY + (point.y - imageRect.minY) / displayScale
        )
    }

    private func originalPixelToViewPoint(_ pixel: CGPoint, imageRect: CGRect, displayScale: CGFloat) -> CGPoint {
        guard let original = state.originalImage else { return .zero }
        let visible = activeVisiblePixelRect(for: original)
        return CGPoint(
            x: imageRect.minX + (pixel.x - visible.minX) * displayScale,
            y: imageRect.minY + (pixel.y - visible.minY) * displayScale
        )
    }

    private func cropViewRect(from normalized: NormalizedCropRect, imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.minX + normalized.x * imageRect.width,
            y: imageRect.minY + normalized.y * imageRect.height,
            width: normalized.width * imageRect.width,
            height: normalized.height * imageRect.height
        )
    }

    private func cropHandle(at point: CGPoint, in cropRect: CGRect) -> CropDragHandle? {
        let cornerRadius: CGFloat = 12
        let edgePad: CGFloat = 9
        let corners: [(CropDragHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: cropRect.minX, y: cropRect.maxY)),
            (.topRight, CGPoint(x: cropRect.maxX, y: cropRect.maxY)),
            (.bottomLeft, CGPoint(x: cropRect.minX, y: cropRect.minY)),
            (.bottomRight, CGPoint(x: cropRect.maxX, y: cropRect.minY))
        ]
        for (handle, pt) in corners where hypot(point.x - pt.x, point.y - pt.y) <= cornerRadius {
            return handle
        }

        if abs(point.x - cropRect.minX) <= edgePad,
           point.y >= cropRect.minY - edgePad,
           point.y <= cropRect.maxY + edgePad {
            return .left
        }
        if abs(point.x - cropRect.maxX) <= edgePad,
           point.y >= cropRect.minY - edgePad,
           point.y <= cropRect.maxY + edgePad {
            return .right
        }
        if abs(point.y - cropRect.maxY) <= edgePad,
           point.x >= cropRect.minX - edgePad,
           point.x <= cropRect.maxX + edgePad {
            return .top
        }
        if abs(point.y - cropRect.minY) <= edgePad,
           point.x >= cropRect.minX - edgePad,
           point.x <= cropRect.maxX + edgePad {
            return .bottom
        }
        if cropRect.contains(point) {
            return .move
        }
        return nil
    }

    private func brushCursorDirtyRect(at point: CGPoint?, displayScale: CGFloat) -> CGRect {
        guard let point else { return .null }
        let diameter = max(6, brushDiameter(at: displayScale) * displayScale)
        let radius = diameter / 2.0 + 4.0
        return CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2.0, height: radius * 2.0)
    }

    private func segmentDirtyRect(
        from p0: CGPoint,
        to p1: CGPoint,
        diameter: CGFloat,
        displayScale: CGFloat,
        imageRect: CGRect
    ) -> CGRect {
        let v0 = originalPixelToViewPoint(p0, imageRect: imageRect, displayScale: displayScale)
        let v1 = originalPixelToViewPoint(p1, imageRect: imageRect, displayScale: displayScale)
        let pad = max(6, (diameter * displayScale) / 2.0 + 6.0)
        let minX = min(v0.x, v1.x) - pad
        let minY = min(v0.y, v1.y) - pad
        let maxX = max(v0.x, v1.x) + pad
        let maxY = max(v0.y, v1.y) + pad
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func zoom(to targetScale: CGFloat, around anchorInView: CGPoint) {
        guard let original = state.originalImage else { return }
        let oldScale = effectiveDisplayScale()
        let oldRect = currentImageRect()
        let visible = activeVisiblePixelRect(for: original)
        let newScale = min(8.0, max(0.1, targetScale))

        let pixel = viewPointToOriginalPixel(anchorInView, imageRect: oldRect, displayScale: oldScale)
        let relPixelX = pixel.x - visible.minX
        let relPixelY = pixel.y - visible.minY
        let newWidth = visible.width * newScale
        let newHeight = visible.height * newScale

        let rawPan = CGSize(
            width: anchorInView.x - relPixelX * newScale - (openViewportSize.width - newWidth) / 2.0,
            height: anchorInView.y - relPixelY * newScale - (bottomOverlayInset + (openViewportSize.height - newHeight) / 2.0)
        )

        panOffset = clampedPanOffset(rawPan, imageSize: CGSize(width: newWidth, height: newHeight))
        state.zoomMode = .custom(newScale)
        lastZoomMode = state.zoomMode
        needsDisplay = true
    }

    private func beginPan(at location: CGPoint) {
        isPanning = true
        panDragLastLocation = location
        updateCursorIfNeeded(for: location)
    }

    private func continuePan(to location: CGPoint) {
        let dx = location.x - panDragLastLocation.x
        let dy = location.y - panDragLastLocation.y
        panDragLastLocation = location

        if state.zoomMode == .fit {
            panOffset = fitOffset
            state.zoomMode = .custom(currentFitDisplayScale())
            lastZoomMode = state.zoomMode
        }
        applyPanDelta(CGSize(width: dx, height: dy))
    }

    private func endPan(at location: CGPoint) {
        isPanning = false
        updateCursorIfNeeded(for: location)
    }

    private func desiredCursorKind(at location: CGPoint?) -> CursorKind {
        guard let location else { return .arrow }
        if isPanning || activeCropHandle == .move {
            return .closedHand
        }
        if isSpacePressed {
            return .openHand
        }
        if sampler != nil { return .crosshair }
        if state.suggestions != nil {
            if suggestion(at: location) != nil { return .pointingHand }
            return .arrow
        }
        if state.isCropping {
            let imageRect = currentImageRect()
            let cropRect = cropViewRect(from: state.draftCropRect, imageRect: imageRect)
            if let handle = cropHandle(at: location, in: cropRect) {
                switch handle {
                case .left, .right: return .horizontalResize
                case .top, .bottom: return .verticalResize
                case .move: return .openHand
                default: return .crosshair
                }
            }
            return .arrow
        }
        if bounds.contains(location), currentImageRect().contains(location) {
            return state.translationID == nil ? .crosshair : .openHand
        }
        return .arrow
    }

    private func applyCursor(_ kind: CursorKind) {
        switch kind {
        case .arrow: NSCursor.arrow.set()
        case .horizontalResize: NSCursor.resizeLeftRight.set()
        case .verticalResize: NSCursor.resizeUpDown.set()
        case .crosshair: NSCursor.crosshair.set()
        case .openHand: NSCursor.openHand.set()
        case .closedHand: NSCursor.closedHand.set()
        case .pointingHand: NSCursor.pointingHand.set()
        }
    }

    private func updateCursorIfNeeded(for location: CGPoint?) {
        let next = desiredCursorKind(at: location)
        guard next != currentCursorKind else { return }
        currentCursorKind = next
        applyCursor(next)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let clipRect = dirtyRect.intersection(bounds)
        guard !clipRect.isEmpty else { return }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let matColor = isDark
            ? NSColor(srgbRed: 0.105, green: 0.105, blue: 0.115, alpha: 1.0)
            : NSColor(srgbRed: 0.965, green: 0.967, blue: 0.976, alpha: 1.0)
        matColor.setFill()
        clipRect.fill()

        guard let original = state.originalImage else {
            return
        }

        let imageRect = currentImageRect()
        guard !imageRect.isEmpty else { return }
        let displayScale = effectiveDisplayScale()
        let visiblePixels = activeVisiblePixelRect(for: original)
        let fullDrawRect = fullImageDrawRect(
            visibleImageRect: imageRect,
            visiblePixelRect: visiblePixels,
            scale: displayScale
        )

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath.clip(clipRect)

        // Soft Preview-style drop shadow
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        shadow.shadowBlurRadius = 18
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.set()
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(rect: imageRect).fill()
        NSGraphicsContext.restoreGraphicsState()

        // Checkerboard background for images with alpha
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: imageRect).addClip()
        Self.checkerboardColor.setFill()
        imageRect.intersection(clipRect).fill()
        NSGraphicsContext.restoreGraphicsState()

        // Draw composited preview (or original while comparing) clipped to active crop rect
        let drawClip = imageRect.intersection(clipRect)
        if let cgContext = NSGraphicsContext.current?.cgContext, !drawClip.isEmpty {
            cgContext.saveGState()
            cgContext.clip(to: drawClip)
            cgContext.interpolationQuality = .high

            if let page = state.displayedTranslation, !state.isComparingOriginal {
                cgContext.draw(page, in: imageRect)
            } else {
                let comparing = state.isComparingOriginal && state.translationID == nil
                if tiles?.draw(in: cgContext, imageRect: fullDrawRect, clip: drawClip,
                               active: activeStroke, original: comparing) != true {
                    // Never display the unredacted source if a mask failed.
                    cgContext.setFillColor(NSColor.windowBackgroundColor.cgColor)
                    cgContext.fill(drawClip)
                }
            }
            cgContext.restoreGState()
        }

        // Subtle crisp border around visible image
        NSColor.separatorColor.withAlphaComponent(0.65).setStroke()
        let borderPath = NSBezierPath(rect: imageRect.insetBy(dx: 0.5, dy: 0.5))
        borderPath.lineWidth = 1
        borderPath.stroke()

        if state.isCropping {
            drawCropOverlay(in: imageRect)
        } else if state.suggestions != nil {
            if !state.isComparingOriginal {
                drawSuggestionBoxes(imageRect: imageRect, displayScale: displayScale)
            }
        } else if let selectionRectPixel = activeSelectionRectPixel {
            drawSelectionOverlay(pixelRect: selectionRectPixel, imageRect: imageRect, displayScale: displayScale)
        } else if state.tool == .mosaic || state.tool == .eraser,
                  state.translationID == nil, sampler == nil,
                  state.busyMessage == nil,
                  !state.isComparingOriginal,
                  !state.isPointerOverFloatingControls,
                  let hoverPoint,
                  !isSpacePressed,
                  !isPanning,
                  bounds.contains(hoverPoint),
                  imageRect.insetBy(dx: -2, dy: -2).contains(hoverPoint) {
            drawBrushCursor(at: hoverPoint, displayScale: displayScale)
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - 自动识别 boxes

    /// View rect of a suggestion, a little larger than the text; nil when cropped away.
    private func suggestionViewRect(_ s: PrivacySuggestion, imageRect: CGRect, displayScale: CGFloat) -> CGRect? {
        let p0 = originalPixelToViewPoint(CGPoint(x: s.rect.minX, y: s.rect.minY), imageRect: imageRect, displayScale: displayScale)
        let p1 = originalPixelToViewPoint(CGPoint(x: s.rect.maxX, y: s.rect.maxY), imageRect: imageRect, displayScale: displayScale)
        let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y), width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
            .intersection(imageRect)
        return r.isNull || r.width < 4 || r.height < 4 ? nil : r
    }

    private func suggestion(at point: CGPoint) -> PrivacySuggestion? {
        guard let session = state.suggestions else { return nil }
        let imageRect = currentImageRect()
        let scale = effectiveDisplayScale()
        // Smallest box first, so a box inside another can still be clicked.
        return session.list
            .compactMap { s in suggestionViewRect(s, imageRect: imageRect, displayScale: scale).map { (s, $0) } }
            .filter { $0.1.contains(point) }
            .min { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }

    private func drawSuggestionBoxes(imageRect: CGRect, displayScale: CGFloat) {
        guard let session = state.suggestions else { return }
        let accent = NSColor.controlAccentColor
        var hovered: (PrivacySuggestion, CGRect, Bool)?
        for s in session.list {
            guard let r = suggestionViewRect(s, imageRect: imageRect, displayScale: displayScale) else { continue }
            let on = !session.off.contains(s.id)
            if s.id == hoveredSuggestionID { hovered = (s, r, on) }
            let path = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
            if on {
                // A thin outline; the effect inside is the preview.
                NSColor.white.withAlphaComponent(0.75).setStroke()
                path.lineWidth = 2.6
                path.stroke()
                accent.setStroke()
                path.lineWidth = 1.2
                path.stroke()
                // Small tick inside the right end of the box, so it never covers a neighbour.
                let d: CGFloat = min(12, r.height - 4)
                guard d >= 7, r.width > d * 2.5 else { continue }
                let badge = CGRect(x: r.maxX - d - (r.height - d) / 2, y: r.midY - d / 2, width: d, height: d)
                NSColor.white.setFill()
                NSBezierPath(ovalIn: badge.insetBy(dx: -1.2, dy: -1.2)).fill()
                accent.setFill()
                NSBezierPath(ovalIn: badge).fill()
                let tick = NSBezierPath()
                tick.move(to: CGPoint(x: badge.minX + d * 0.27, y: badge.minY + d * 0.52))
                tick.line(to: CGPoint(x: badge.minX + d * 0.44, y: badge.minY + d * 0.33))
                tick.line(to: CGPoint(x: badge.minX + d * 0.74, y: badge.minY + d * 0.68))
                tick.lineWidth = max(1.3, d * 0.13)
                tick.lineCapStyle = .round
                tick.lineJoinStyle = .round
                NSColor.white.setStroke()
                tick.stroke()
            } else {
                // Skipped: only a dashed outline, nothing over the text.
                path.lineWidth = 1.2
                path.setLineDash([4, 3], count: 2, phase: 0)
                NSColor.secondaryLabelColor.setStroke()
                path.stroke()
            }
        }
        // The kind is named only for the box under the pointer.
        if let (s, r, on) = hovered {
            let kind = s.kind == .code ? s.text : s.kind.title
            let read = s.kind == .code || s.text.isEmpty ? "" : "「\(s.text.count > 18 ? String(s.text.prefix(18)) + "…" : s.text)」"
            let label = on ? "\(kind)\(read) · 点击不打码" : "\(kind)\(read) · 点击打码"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            var tag = CGRect(x: r.minX, y: r.maxY + 4, width: size.width + 14, height: size.height + 6)
            if tag.maxY > bounds.maxY - 54 { tag.origin.y = r.minY - tag.height - 4 }
            tag.origin.x = min(tag.minX, bounds.maxX - tag.width - 6)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            (on ? accent : NSColor.darkGray).setFill()
            NSBezierPath(roundedRect: tag, xRadius: tag.height / 2, yRadius: tag.height / 2).fill()
            NSGraphicsContext.restoreGraphicsState()
            (label as NSString).draw(at: CGPoint(x: tag.minX + 7, y: tag.minY + 3), withAttributes: attrs)
        }
    }

    private func drawSelectionOverlay(pixelRect: CGRect, imageRect: CGRect, displayScale: CGFloat) {
        let p0 = originalPixelToViewPoint(CGPoint(x: pixelRect.minX, y: pixelRect.minY), imageRect: imageRect, displayScale: displayScale)
        let p1 = originalPixelToViewPoint(CGPoint(x: pixelRect.maxX, y: pixelRect.maxY), imageRect: imageRect, displayScale: displayScale)
        let viewRect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: abs(p1.x - p0.x),
            height: abs(p1.y - p0.y)
        )
        guard !viewRect.isEmpty else { return }

        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(rect: viewRect).fill()

        let outer = NSBezierPath(rect: viewRect)
        outer.lineWidth = 2.0
        NSColor.white.withAlphaComponent(0.95).setStroke()
        outer.stroke()

        let inner = NSBezierPath(rect: viewRect)
        inner.lineWidth = 1.2
        inner.setLineDash([5, 4], count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        inner.stroke()
    }

    private func drawCropOverlay(in imageRect: CGRect) {
        let opening = CGRect(x: 0, y: bottomOverlayInset, width: bounds.width, height: openViewportSize.height)
        let visible = imageRect.intersection(opening.insetBy(dx: 14, dy: 14))
        if readingScale != nil, !visible.isEmpty {
            state.cropViewport = NormalizedCropRect(
                x: (visible.minX - imageRect.minX) / imageRect.width,
                y: (visible.minY - imageRect.minY) / imageRect.height,
                width: visible.width / imageRect.width, height: visible.height / imageRect.height)
        } else { state.cropViewport = nil }
        let cropBox = cropViewRect(from: state.draftCropRect, imageRect: imageRect)

        // Dim outside areas inside imageRect
        let maskPath = NSBezierPath(rect: imageRect)
        maskPath.appendRect(cropBox)
        maskPath.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.52).setFill()
        maskPath.fill()

        // Rule of thirds grid
        NSColor.white.withAlphaComponent(0.35).setStroke()
        let gridPath = NSBezierPath()
        gridPath.lineWidth = 0.75
        for i in 1...2 {
            let f = CGFloat(i) / 3.0
            let gx = cropBox.minX + cropBox.width * f
            gridPath.move(to: CGPoint(x: gx, y: cropBox.minY))
            gridPath.line(to: CGPoint(x: gx, y: cropBox.maxY))
            let gy = cropBox.minY + cropBox.height * f
            gridPath.move(to: CGPoint(x: cropBox.minX, y: gy))
            gridPath.line(to: CGPoint(x: cropBox.maxX, y: gy))
        }
        gridPath.stroke()

        // Crop border
        NSColor.white.withAlphaComponent(0.96).setStroke()
        let border = NSBezierPath(rect: cropBox.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1.5
        border.stroke()

        // Corner L handles & mid-edge bars
        let cornerLen: CGFloat = min(18, min(cropBox.width, cropBox.height) * 0.28)
        let handlePath = NSBezierPath()
        handlePath.lineWidth = 3.0
        handlePath.lineCapStyle = .round

        // Bottom-left
        handlePath.move(to: CGPoint(x: cropBox.minX, y: cropBox.minY + cornerLen))
        handlePath.line(to: CGPoint(x: cropBox.minX, y: cropBox.minY))
        handlePath.line(to: CGPoint(x: cropBox.minX + cornerLen, y: cropBox.minY))
        // Bottom-right
        handlePath.move(to: CGPoint(x: cropBox.maxX - cornerLen, y: cropBox.minY))
        handlePath.line(to: CGPoint(x: cropBox.maxX, y: cropBox.minY))
        handlePath.line(to: CGPoint(x: cropBox.maxX, y: cropBox.minY + cornerLen))
        // Top-left
        handlePath.move(to: CGPoint(x: cropBox.minX, y: cropBox.maxY - cornerLen))
        handlePath.line(to: CGPoint(x: cropBox.minX, y: cropBox.maxY))
        handlePath.line(to: CGPoint(x: cropBox.minX + cornerLen, y: cropBox.maxY))
        // Top-right
        handlePath.move(to: CGPoint(x: cropBox.maxX - cornerLen, y: cropBox.maxY))
        handlePath.line(to: CGPoint(x: cropBox.maxX, y: cropBox.maxY))
        handlePath.line(to: CGPoint(x: cropBox.maxX, y: cropBox.maxY - cornerLen))

        let exposed = cropBox.intersection(opening)
        let midX = exposed.isNull ? cropBox.midX : exposed.midX
        let midY = exposed.isNull ? cropBox.midY : exposed.midY
        let edgeLen: CGFloat = min(14, min(cropBox.width, cropBox.height) * 0.22)
        handlePath.move(to: CGPoint(x: midX - edgeLen * 0.5, y: cropBox.maxY))
        handlePath.line(to: CGPoint(x: midX + edgeLen * 0.5, y: cropBox.maxY))
        handlePath.move(to: CGPoint(x: midX - edgeLen * 0.5, y: cropBox.minY))
        handlePath.line(to: CGPoint(x: midX + edgeLen * 0.5, y: cropBox.minY))
        handlePath.move(to: CGPoint(x: cropBox.minX, y: midY - edgeLen * 0.5))
        handlePath.line(to: CGPoint(x: cropBox.minX, y: midY + edgeLen * 0.5))
        handlePath.move(to: CGPoint(x: cropBox.maxX, y: midY - edgeLen * 0.5))
        handlePath.line(to: CGPoint(x: cropBox.maxX, y: midY + edgeLen * 0.5))

        NSColor.black.withAlphaComponent(0.55).setStroke()
        let thickness = handlePath.lineWidth
        handlePath.lineWidth = thickness + 2
        handlePath.stroke()
        handlePath.lineWidth = thickness
        NSColor.white.setStroke()
        handlePath.stroke()
    }

    private func drawBrushCursor(at center: CGPoint, displayScale: CGFloat) {
        let diameter = max(6, brushDiameter(at: displayScale) * displayScale)
        let circleRect = CGRect(
            x: center.x - diameter / 2.0,
            y: center.y - diameter / 2.0,
            width: diameter,
            height: diameter
        )

        let outerPath = NSBezierPath(ovalIn: circleRect)
        outerPath.lineWidth = 2.0
        if state.tool == .eraser {
            outerPath.setLineDash([4, 3], count: 2, phase: 0)
        }
        NSColor.white.withAlphaComponent(0.92).setStroke()
        outerPath.stroke()

        let innerPath = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.75, dy: 0.75))
        innerPath.lineWidth = 1.0
        if state.tool == .eraser {
            innerPath.setLineDash([4, 3], count: 2, phase: 0)
        }
        NSColor.black.withAlphaComponent(0.75).setStroke()
        innerPath.stroke()
    }

    // MARK: - Pointer & Gesture Events

    override func cursorUpdate(with event: NSEvent) {
        guard isPointerOnCanvas(atWindowPoint: event.locationInWindow) else {
            clearHoverCursor()
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        let next = desiredCursorKind(at: location)
        currentCursorKind = next
        applyCursor(next)
    }

    private func handlePointerMove(atWindowPoint windowPoint: CGPoint) {
        guard isPointerOnCanvas(atWindowPoint: windowPoint) else {
            clearHoverCursor()
            return
        }
        let location = convert(windowPoint, from: nil)
        previousHoverPoint = hoverPoint
        hoverPoint = location
        updateCursorIfNeeded(for: location)
        if state.suggestions != nil {
            let id = suggestion(at: location)?.id
            if id != hoveredSuggestionID {
                hoveredSuggestionID = id
                needsDisplay = true
            }
            return
        }
        let scale = effectiveDisplayScale()
        let dirty = brushCursorDirtyRect(at: previousHoverPoint, displayScale: scale)
            .union(brushCursorDirtyRect(at: hoverPoint, displayScale: scale))
        if !dirty.isNull {
            setNeedsDisplay(dirty)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        handlePointerMove(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        handlePointerMove(atWindowPoint: event.locationInWindow)
    }

    override func mouseDown(with event: NSEvent) {
        syncStateIfNeeded()
        guard isPointerOnCanvas(atWindowPoint: event.locationInWindow) else {
            clearHoverCursor()
            return
        }
        window?.makeFirstResponder(self)
        if state.isFilmstripExpandedWhileZoomed {
            state.isFilmstripExpandedWhileZoomed = false
        }
        let location = convert(event.locationInWindow, from: nil)
        previousHoverPoint = hoverPoint
        hoverPoint = location

        if isSpacePressed {
            beginPan(at: location)
            return
        }

        guard let original = state.originalImage else { return }
        let rect = currentImageRect()
        let displayScale = effectiveDisplayScale()

        if let sampler {
            if rect.contains(location), rect.width > 0, rect.height > 0 {
                sampler.sample(x: (location.x - rect.minX) / rect.width,
                               y: (rect.maxY - location.y) / rect.height)
            }
            return
        }

        // While suggestions are shown a click switches a box; nothing is painted.
        if let session = state.suggestions {
            if let hit = suggestion(at: location) {
                state.toggleSuggestions([hit.id], on: session.off.contains(hit.id))
            }
            return
        }
        if state.busyMessage != nil { return }

        if state.isCropping {
            let cropBox = cropViewRect(from: state.draftCropRect, imageRect: rect)
            if let handle = cropHandle(at: location, in: cropBox) {
                activeCropHandle = handle
                cropDragStartLocation = CGPoint(x: location.x - rect.minX, y: location.y - rect.minY)
                cropDragStartRect = state.draftCropRect
                updateCursorIfNeeded(for: location)
            }
            return
        }

        if state.translationID != nil {
            beginPan(at: location)
            return
        }
        if state.tool == .rectangle {
            guard rect.insetBy(dx: -4, dy: -4).contains(location) else { return }
            let clampedStart = clampedPixel(at: location, imageRect: rect, displayScale: displayScale, original: original)
            activeSelectionStartPixel = clampedStart
            activeSelectionRectPixel = CGRect(origin: clampedStart, size: .zero)
            needsDisplay = true
            return
        }

        if state.tool.isAnnotation {
            guard rect.insetBy(dx: -4, dy: -4).contains(location) else { return }
            let pixel = clampedPixel(at: location, imageRect: rect, displayScale: displayScale, original: original)
            arrowGesture = state.tool == .arrow
                ? ArrowGesture(start: pixel, curved: state.ink.curved != event.modifierFlags.contains(.shift)) : nil
            activeStroke = MosaicStroke(
                tool: state.tool,
                diameter: state.inkWidthInOriginalPixels,
                points: [pixel],
                color: state.inkColor
            )
            needsDisplay = true
            return
        }

        let brushRadiusView = max(4, (brushDiameter(at: displayScale) * displayScale) / 2.0)

        guard rect.insetBy(dx: -brushRadiusView, dy: -brushRadiusView).contains(location) else {
            return
        }

        let pixelPoint = viewPointToOriginalPixel(location, imageRect: rect, displayScale: displayScale)
        let stroke = MosaicStroke(
            tool: state.tool,
            diameter: brushDiameter(at: displayScale),
            points: [pixelPoint],
            effectStyle: state.effectStyle,
            granularity: state.granularity
        )
        activeStroke = stroke

        let dirty = segmentDirtyRect(
            from: pixelPoint, to: pixelPoint, diameter: stroke.diameter,
            displayScale: displayScale, imageRect: rect
        ).union(brushCursorDirtyRect(at: hoverPoint, displayScale: displayScale))
        setNeedsDisplay(dirty)
    }

    private func selectionRect(from start: CGPoint, to location: CGPoint, in original: CGImage) -> CGRect {
        let pixel = clampedPixel(at: location, imageRect: currentImageRect(), displayScale: effectiveDisplayScale(), original: original)
        return CGRect(x: start.x, y: start.y, width: pixel.x - start.x, height: pixel.y - start.y).standardized
    }

    /// Pen and arrow stay inside the visible (cropped) part of the picture.
    private func clampedPixel(at location: CGPoint, imageRect: CGRect, displayScale: CGFloat, original: CGImage) -> CGPoint {
        let raw = viewPointToOriginalPixel(location, imageRect: imageRect, displayScale: displayScale)
        let visible = activeVisiblePixelRect(for: original)
        return CGPoint(
            x: max(visible.minX, min(visible.maxX, raw.x)),
            y: max(visible.minY, min(visible.maxY, raw.y))
        )
    }

    private func updateCrop(at location: CGPoint) {
        if state.isCropping, let handle = activeCropHandle, let original = state.originalImage {
            let imageRect = currentImageRect()
            guard imageRect.width > 0, imageRect.height > 0 else { return }
            let deltaNorm = CGSize(
                width: (location.x - imageRect.minX - cropDragStartLocation.x) / imageRect.width,
                height: (location.y - imageRect.minY - cropDragStartLocation.y) / imageRect.height
            )
            let ratio = state.cropAspectPreset.targetAspectRatio(
                originalWidth: original.width,
                originalHeight: original.height
            )
            state.draftCropRect = CanvasNavigationMath.adjustedCropRect(
                from: cropDragStartRect,
                handle: handle,
                deltaNormalized: deltaNorm,
                aspectRatio: ratio,
                imageWidth: CGFloat(original.width),
                imageHeight: CGFloat(original.height)
            )
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard lastItemID == state.currentItem?.id else { discardGesture(); return }
        let location = convert(event.locationInWindow, from: nil)
        previousHoverPoint = hoverPoint
        hoverPoint = location

        if isPanning {
            continuePan(to: location)
            return
        }

        if let handle = activeCropHandle {
            updateCrop(at: location)
            if readingScale != nil, handle != .left, handle != .right,
               handle != .move || cropDragStartRect.height < 1 {
                let lower = bottomOverlayInset + 10
                let upper = max(lower, bounds.height - topOverlayInset - 10)
                cropScroller.follow(y: location.y, range: lower...upper) { [weak self] dy in
                    guard let self, activeCropHandle != nil else { return }
                    guard window?.isKeyWindow == true, NSEvent.pressedMouseButtons & 1 != 0 else {
                        cropScroller.stop()
                        return
                    }
                    applyPanDelta(CGSize(width: 0, height: -dy))
                    if let hoverPoint { updateCrop(at: hoverPoint) }
                }
            }
            return
        }

        guard let original = state.originalImage else { return }
        if let start = activeSelectionStartPixel {
            activeSelectionRectPixel = selectionRect(from: start, to: location, in: original)
            needsDisplay = true
            return
        }

        let rect = currentImageRect()
        let displayScale = effectiveDisplayScale()
        guard let tool = activeStroke?.tool, let previousPoint = activeStroke?.points.last,
              let diameter = activeStroke?.diameter else { return }
        let pixelPoint = tool.isAnnotation
            ? clampedPixel(at: location, imageRect: rect, displayScale: displayScale, original: original)
            : viewPointToOriginalPixel(location, imageRect: rect, displayScale: displayScale)
        if tool == .arrow {
            guard let points = arrowGesture?.points(to: pixelPoint, inside: activeVisiblePixelRect(for: original)) else { return }
            activeStroke?.points = points
            needsDisplay = true
            return
        }
        let minDistance = (tool == .pen ? 0.75 : 0.5) / max(0.1, displayScale)
        if hypot(pixelPoint.x - previousPoint.x, pixelPoint.y - previousPoint.y) < minDistance {
            let cursorDirty = brushCursorDirtyRect(at: previousHoverPoint, displayScale: displayScale)
                .union(brushCursorDirtyRect(at: hoverPoint, displayScale: displayScale))
            if !cursorDirty.isNull { setNeedsDisplay(cursorDirty) }
            return
        }

        // Mutate the sole owner so Swift can grow the path in place.
        activeStroke?.points.append(pixelPoint)
        let dirty = segmentDirtyRect(
            from: previousPoint,
            to: pixelPoint,
            diameter: diameter,
            displayScale: displayScale,
            imageRect: rect
        )
        .union(brushCursorDirtyRect(at: previousHoverPoint, displayScale: displayScale))
        .union(brushCursorDirtyRect(at: hoverPoint, displayScale: displayScale))
        setNeedsDisplay(dirty)
    }

    override func mouseUp(with event: NSEvent) {
        guard lastItemID == state.currentItem?.id else { discardGesture(); return }
        defer {
            if !isPointerOnCanvas(atWindowPoint: event.locationInWindow) { clearHoverCursor() }
        }
        if isPanning {
            endPan(at: convert(event.locationInWindow, from: nil))
            return
        }

        if activeCropHandle != nil {
            updateCrop(at: convert(event.locationInWindow, from: nil))
            activeCropHandle = nil
            updateCursorIfNeeded(for: convert(event.locationInWindow, from: nil))
            return
        }

        if let start = activeSelectionStartPixel, let original = state.originalImage {
            // A fast drag may have no intervening mouseDragged event.
            let finalRect = selectionRect(from: start, to: convert(event.locationInWindow, from: nil), in: original)
            activeSelectionStartPixel = nil
            activeSelectionRectPixel = nil
            if finalRect.width >= 2, finalRect.height >= 2 {
                let stroke = MosaicStroke(
                    tool: .rectangle,
                    rect: finalRect,
                    effectStyle: state.effectStyle,
                    granularity: state.granularity
                )
                state.commitStroke(stroke)
                syncStateIfNeeded()
            }
            needsDisplay = true
            return
        }

        guard var stroke = activeStroke else { return }
        activeStroke = nil
        if stroke.isAnnotation, let original = state.originalImage {
            let tip = clampedPixel(at: convert(event.locationInWindow, from: nil), imageRect: currentImageRect(),
                                   displayScale: effectiveDisplayScale(), original: original)
            if stroke.tool == .arrow, var gesture = arrowGesture {
                stroke.points = gesture.points(to: tip, inside: activeVisiblePixelRect(for: original))
            } else if stroke.tool == .pen, stroke.points.last != tip {
                stroke.points.append(tip)
            }
        } else if stroke.tool == .eraser || stroke.tool == .mosaic {
            let end = viewPointToOriginalPixel(convert(event.locationInWindow, from: nil),
                imageRect: currentImageRect(), displayScale: effectiveDisplayScale())
            if stroke.points.last != end { stroke.points.append(end) }
        }
        arrowGesture = nil
        needsDisplay = true
        // A click with the pen is a dot. The arrow needs a direction.
        if stroke.tool == .arrow, let a = stroke.points.first, let b = stroke.points.last,
           hypot(b.x - a.x, b.y - a.y) <= 4 { return }
        state.commitStroke(stroke)
        syncStateIfNeeded()
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard state.hasImage else { return }
        let location = convert(event.locationInWindow, from: nil)
        hoverPoint = location
        beginPan(at: location)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard isPanning else { return }
        let location = convert(event.locationInWindow, from: nil)
        hoverPoint = location
        continuePan(to: location)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard isPanning else { return }
        endPan(at: convert(event.locationInWindow, from: nil))
    }

    override func otherMouseDown(with event: NSEvent) {
        guard state.hasImage, event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil)
        hoverPoint = location
        beginPan(at: location)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard isPanning, event.buttonNumber == 2 else {
            super.otherMouseDragged(with: event)
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        hoverPoint = location
        continuePan(to: location)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard isPanning, event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        endPan(at: convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        guard state.hasImage else { return }
        let anchor = convert(event.locationInWindow, from: nil)
        zoom(to: effectiveDisplayScale() * exp(event.magnification), around: anchor)
    }

    private func applyPanDelta(_ delta: CGSize) {
        if state.zoomMode == .fit, let readingScale {
            panOffset = fitOffset
            state.zoomMode = .custom(readingScale)
            lastZoomMode = state.zoomMode
        }
        let rect = currentImageRect()
        let nextOffset = clampedPanOffset(
            CGSize(width: panOffset.width + delta.width, height: panOffset.height + delta.height),
            imageSize: rect.size
        )
        if nextOffset != panOffset {
            panOffset = nextOffset
            needsDisplay = true
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard state.hasImage, isPointerOnCanvas(atWindowPoint: event.locationInWindow) else {
            super.scrollWheel(with: event)
            return
        }

        let anchor = convert(event.locationInWindow, from: nil)
        hoverPoint = anchor

        let isTrackpadGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        let action = CanvasNavigationMath.classifyScrollWheel(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isTrackpadGesture: isTrackpadGesture,
            isCommandPressed: event.modifierFlags.contains(.command),
            reading: readingScale != nil
        )

        switch action {
        case .zoom(let factor):
            guard activeCropHandle == nil else { return }
            zoom(to: effectiveDisplayScale() * factor, around: anchor)
        case .pan(let delta):
            applyPanDelta(delta)
            if activeCropHandle != nil { updateCrop(at: anchor) }
        case .ignore:
            break
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, activeStroke != nil || activeSelectionStartPixel != nil {
            discardGesture()
            needsDisplay = true
            return
        }
        if let sampler, event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch event.keyCode {
            case 53 where sampler.picking: sampler.picking = false; return
            case 123: sampler.move(.left); return
            case 124: sampler.move(.right); return
            case 125: sampler.move(.down); return
            case 126: sampler.move(.up); return
            case 36, 76: sampler.copy(); return
            default: break
            }
        }
        if event.keyCode == 53, state.translationID != nil {
            state.endTranslationPreview()
            return
        }
        if state.busyMessage != nil, event.keyCode == 53 { // Escape stops recognising pages
            state.cancelBusyWork()
            return
        }
        if state.suggestions != nil {
            if event.keyCode == 36 || event.keyCode == 76 {
                Task { await state.applySuggestions() }
                return
            }
            if event.keyCode == 53 {
                state.cancelSuggestions()
                return
            }
        }
        if state.isCropping {
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                state.applyCrop()
                return
            }
            if event.keyCode == 53 { // Escape
                state.cancelCrop()
                return
            }
        }

        if state.hasImage, !state.isEditingTextInput, !state.isCropping, event.keyCode == 42 { // Backslash hold to compare
            if !event.isARepeat {
                state.isComparingOriginal = true
            }
            return
        }

        if event.keyCode == 49 { // Spacebar
            if !isSpacePressed {
                isSpacePressed = true
                updateCursorIfNeeded(for: hoverPoint)
                let dirty = brushCursorDirtyRect(at: hoverPoint, displayScale: effectiveDisplayScale())
                if !dirty.isNull {
                    setNeedsDisplay(dirty)
                }
            }
            return
        }

        if state.hasImage, !state.isEditingTextInput, readingScale != nil,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            let step = max(44, openViewportSize.height - 40)
            let height = currentImageRect().height
            switch event.keyCode {
            case 115: applyPanDelta(CGSize(width: 0, height: -height)); return // Home
            case 119: applyPanDelta(CGSize(width: 0, height: height)); return // End
            case 116: applyPanDelta(CGSize(width: 0, height: -step)); return // Page Up
            case 121: applyPanDelta(CGSize(width: 0, height: step)); return // Page Down
            default: break
            }
        }
        if state.hasImage,
           let delta = CanvasNavigationMath.arrowPanDelta(
               keyCode: event.keyCode,
               viewportSize: openViewportSize,
               isFine: event.modifierFlags.contains(.shift)
           ) {
            applyPanDelta(delta)
            return
        }

        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 42 {
            state.isComparingOriginal = false
            return
        }
        if event.keyCode == 49 {
            isSpacePressed = false
            isPanning = false
            updateCursorIfNeeded(for: hoverPoint)
            let dirty = brushCursorDirtyRect(at: hoverPoint, displayScale: effectiveDisplayScale())
            if !dirty.isNull {
                setNeedsDisplay(dirty)
            }
            return
        }
        super.keyUp(with: event)
    }
}
