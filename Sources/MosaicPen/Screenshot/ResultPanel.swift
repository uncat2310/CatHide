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

struct ResultHeader: View {
    let title: String
    let symbol: String
    var pin: ((Bool) -> Void)? = nil
    let close: () -> Void
    @State private var pinned = false
    var body: some View {
        HStack(spacing: 4) {
            Label(title, systemImage: symbol).labelStyle(.titleAndIcon).font(.headline)
            Spacer()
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
