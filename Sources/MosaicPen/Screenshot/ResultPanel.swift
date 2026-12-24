import MosaicCore
import SwiftUI

/// One transient result at a time. A pinned result stays available for comparison.
@MainActor final class ResultPanel: NSPanel, NSWindowDelegate {
    private static var openPanels: [ResultPanel] = []
    private var pinned = false
    private var anchor = CGRect.zero
    private var lastPlacement = CGRect.zero
    var choosingFile = false
    override var canBecomeKey: Bool { true }

    static func show(near rect: CGRect?, image: CGImage? = nil, scale: CGFloat = 1, text: String = "") {
        for panel in openPanels where !panel.pinned { panel.close() }
        let panel = ResultPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.anchor = rect ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .floating
        panel.isExcludedFromWindowsMenu = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.delegate = panel
        panel.title = image == nil ? "划词翻译" : "识别结果"
        let view = ReadingView(image: image, scale: scale, initial: text,
            resize: { [weak panel] in panel?.resize($0) },
            pin: { [weak panel] in panel?.pinned = $0 },
            close: { [weak panel] in panel?.close() })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        panel.resize(CGSize(width: 366, height: image == nil ? 308 : 196))
        openPanels.append(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    private func resize(_ size: CGSize) {
        let point = CGPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        guard let area = screen?.visibleFrame.insetBy(dx: 6, dy: 6) else { return }
        var next = ResultLayout.frame(near: anchor, size: size, within: area)
        if !lastPlacement.isEmpty && frame.origin != lastPlacement.origin {
            // Preserve a user-positioned panel's top left when a slow OCR
            // response arrives or the user switches from text to a table.
            let visible = self.screen?.visibleFrame.insetBy(dx: 6, dy: 6) ?? area
            next.size.width = min(visible.width, size.width)
            next.size.height = min(visible.height, size.height)
            next.origin.x = min(max(visible.minX, frame.minX), visible.maxX - next.width)
            next.origin.y = min(max(visible.minY, frame.maxY - next.height), visible.maxY - next.height)
            setFrame(next, display: true)
            return
        }
        setFrame(next, display: true)
        lastPlacement = frame
    }

    func windowDidResignKey(_ notification: Notification) {
        if !pinned && !choosingFile && attachedSheet == nil { close() }
    }

    func windowWillClose(_ notification: Notification) {
        delegate = nil
        contentView = nil
        Self.openPanels.removeAll { $0 === self }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .command && event.charactersIgnoringModifiers == "w" ||
            event.keyCode == 53 && (firstResponder as? NSTextView)?.hasMarkedText() != true {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func cancelOperation(_ sender: Any?) { close() }
}

/// A floating panel must never take space away from the scaled canvas.
/// Both editor and multi-display preview use the same bounded drag region.
struct ImageToolPanel: View {
    var image: CGImage?
    var scale: CGFloat = 1
    var palette: PaletteSelection?
    var useInk: ((Palette) -> Void)? = nil
    let close: () -> Void
    @State private var readingSize = CGSize(width: 344, height: 128)
    @State private var measured = CGSize.zero
    @State private var offset = CGSize.zero
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { geometry in
            let room = geometry.size
            let width = min(room.width, palette != nil ? 300 : min(544, readingSize.width))
            let height = min(room.height, palette != nil ? measured.height : readingSize.height)
            let position = Self.position(offset + drag, width: width, height: height, in: room)
            Group {
                if let palette {
                    if !palette.picking {
                        PaletteView(model: palette, useInk: useInk, pick: { palette.picking = true }, close: close)
                    }
                } else if let image {
                    ReadingView(image: image, scale: scale, resize: { readingSize = $0 }, close: close)
                        .frame(height: height)
                }
            }
            .frame(width: width)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { if $0.height > 0 { measured = $0 } }
            .contentShape(RoundedRectangle(cornerRadius: 20))
            .onHover { inside in if inside { NSCursor.arrow.set() } }
            .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($drag) { value, current, _ in
                    if Self.headerHit(value, origin: geometry.frame(in: .global).origin,
                        position: Self.position(offset, width: width, height: height, in: room), width: width) {
                        current = value.translation
                    }
                }
                .onEnded { value in
                    let start = Self.position(offset, width: width, height: height, in: room)
                    if Self.headerHit(value, origin: geometry.frame(in: .global).origin, position: start, width: width) {
                        let end = Self.position(offset + value.translation, width: width, height: height, in: room)
                        offset = CGSize(width: end.x - (room.width - width), height: end.y)
                    }
                })
            .offset(x: position.x, y: position.y)
        }
    }

    private static func headerHit(_ event: DragGesture.Value, origin: CGPoint, position: CGPoint, width: CGFloat) -> Bool {
        CGRect(x: origin.x + position.x, y: origin.y + position.y, width: max(0, width - 75), height: 42)
            .contains(event.startLocation)
    }

    static func position(_ offset: CGSize, width: CGFloat, height: CGFloat, in room: CGSize) -> CGPoint {
        let right = max(0, room.width - width)
        return CGPoint(x: min(right, max(0, right + offset.width)),
                       y: min(max(0, room.height - height), max(0, offset.height)))
    }
}

private extension CGSize {
    static func + (lhs: Self, rhs: Self) -> Self {
        .init(width: lhs.width + rhs.width, height: lhs.height + rhs.height)
    }
}

struct ResultHeader: View {
    let title: String
    let symbol: String
    var pin: ((Bool) -> Void)? = nil
    var pick: (() -> Void)? = nil
    let close: () -> Void
    @State private var pinned = false
    var body: some View {
        HStack(spacing: 4) {
            Label(title, systemImage: symbol).labelStyle(.titleAndIcon).font(.headline)
            Spacer()
            if let pick {
                Button("在图片上取色", systemImage: "eyedropper", action: pick)
                    .buttonStyle(ToolButtonStyle(side: 30)).help("隐藏面板，点击图片取色")
            }
            if let pin {
                Button(pinned ? "取消固定" : "固定", systemImage: pinned ? "pin.fill" : "pin") {
                    pinned.toggle()
                    pin(pinned)
                }.buttonStyle(ToolButtonStyle(selected: pinned, side: 30)).help(pinned ? "取消固定" : "固定")
            }
            Button("关闭", systemImage: "xmark", action: close)
                .buttonStyle(ToolButtonStyle(side: 30)).help("关闭 (Esc)")
                .keyboardShortcut(.cancelAction)
        }.labelStyle(.iconOnly)
    }
}
