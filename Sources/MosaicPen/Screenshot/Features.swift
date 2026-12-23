import KeyboardShortcuts
import MosaicCore
import SwiftUI

enum Feature: String, CaseIterable {
    case redact = "a"
    case ocr = "o"
    case translate = "t"
    case palette = "c"
    case pin = "p"
    case scroll = "l"
    case record = "r"
    case edit = "e"
    var key: String { UserDefaults.standard.string(forKey: "capture.key." + rawValue) ?? rawValue }
    var title: String {
        switch self {
        case .redact: "快捷打码"
        case .ocr: "识别文字与表格"
        case .translate: "原位翻译"
        case .palette: "取色与配色"
        case .pin: "贴到屏幕"
        case .scroll: "长截图"
        case .record: "录屏"
        case .edit: "精修"
        }
    }
    var icon: String {
        switch self {
        case .redact: "lock.shield"
        case .ocr: "text.viewfinder"
        case .translate: "character.bubble"
        case .palette: "eyedropper"
        case .pin: "pin"
        case .scroll: "arrow.up.and.down.text.horizontal"
        case .record: "record.circle"
        case .edit: "slider.horizontal.3"
        }
    }
    @MainActor func open(_ image: CGImage, scale: CGFloat = 1, at rect: CGRect? = nil) {
        switch self {
        case .pin: Pin.show(image, scale: scale, rect: rect)
        case .ocr: ResultPanel.show(near: rect, image: image, scale: scale)
        default: break
        }
    }
}

extension Feature {
    var editorAction: AppShortcutAction? {
        switch self {
        case .redact: .autoDetect
        case .translate: .translateImage
        case .palette: .pickColors
        case .ocr: .extractText
        default: nil
        }
    }
    fileprivate var compactTitle: String {
        switch self {
        case .redact: "自动打码"
        case .ocr: "识别文字"
        case .translate: "翻译"
        case .palette: "取色"
        case .pin: "贴图"
        default: title
        }
    }
}

struct FeatureSettings: View {
    let store: ShortcutStore
    @State private var keys = Feature.allCases.map(\.key)
    @State private var listening: Feature?
    @State private var monitor: Any?
    @State private var message: String?
    private let pairs: [[Feature]] = [
        [.ocr, .translate], [.redact, .palette], [.pin, .scroll], [.record, .edit],
    ]
    var body: some View {
        Form {
            Section("全局快捷键") {
                LabeledContent("截图 / 录屏") { KeyboardShortcuts.Recorder(for: .screenshot) }
                LabeledContent("划词翻译") { KeyboardShortcuts.Recorder(for: .translateSelection) }
            }
            Section {
                ForEach(pairs.indices, id: \.self) { i in
                    HStack(spacing: 20) {
                        cell(pairs[i][0])
                        Divider().frame(height: 20)
                        cell(pairs[i][1])
                    }
                }
            } header: {
                HStack {
                    Text("截图功能键")
                    Spacer()
                    Button("恢复默认") {
                        stop()
                        for feature in Feature.allCases {
                            UserDefaults.standard.removeObject(forKey: "capture.key." + feature.rawValue)
                            if let action = feature.editorAction { store.reset(action) }
                        }
                        keys = Feature.allCases.map(\.rawValue)
                    }.buttonStyle(.link).font(.callout)
                        .disabled(keys == Feature.allCases.map(\.rawValue))
                        .accessibilityLabel("恢复默认截图功能键")
                }
            } footer: {
                if let message {
                    Text(message).foregroundStyle(.orange)
                } else if listening != nil {
                    Text("按字母或数字，Esc 取消")
                }
            }
        }
        .frame(height: 444)
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }
    func cell(_ feature: Feature) -> some View {
        let active = listening == feature
        return HStack {
            Image(systemName: feature.icon).frame(width: 20).foregroundStyle(.secondary)
            Text(feature.compactTitle)
            Spacer()
            Button {
                if active { stop() } else { begin(feature) }
            } label: {
                Text(active ? "…" : (keys[Feature.allCases.firstIndex(of: feature)!]).uppercased())
                    .font(.system(size: 13, weight: .semibold, design: .rounded)).frame(width: 38, height: 23)
            }.buttonStyle(.bordered).tint(active ? Color.accentColor : nil)
                .accessibilityLabel(feature.title)
                .accessibilityValue(active ? "等待输入" : feature.key.uppercased())
                .accessibilityHint(active ? "按字母或数字，Esc 取消" : "修改快捷键")
                .help("修改" + feature.title + "快捷键")
        }.frame(maxWidth: .infinity)
    }
    func begin(_ feature: Feature) {
        stop()
        listening = feature
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
            guard event.type == .keyDown else {
                stop()
                return event
            }
            if event.keyCode == 53 {
                stop()
                return nil
            }
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                stop()
                return event
            }
            guard let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1,
                "abcdefghijklmnopqrstuvwxyz0123456789".contains(key)
            else {
                message = "请按字母或数字"
                return nil
            }
            if let other = Feature.allCases.first(where: { $0 != feature && $0.key == key }) {
                message = "已用于" + other.compactTitle
                return nil
            }
            if let tool = ["b": "画笔", "v": "箭头", "m": "马赛克", "x": "橡皮擦"][key] {
                message = "已用于" + tool
                return nil
            }
            if let action = feature.editorAction,
                let conflict = store.setCombo(ShortcutCombo(key: key), for: action)
            {
                message = "已用于" + conflict.title
                return nil
            }
            keys[Feature.allCases.firstIndex(of: feature)!] = key
            UserDefaults.standard.set(key, forKey: "capture.key." + feature.rawValue)
            stop()
            return nil
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        listening = nil
        message = nil
    }
}

@MainActor func copyText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

@MainActor final class ToolWindow: NSWindow, NSWindowDelegate {
    private static var windows: [ToolWindow] = []
    func present() {
        delegate = self
        isReleasedWhenClosed = false
        Self.windows.append(self)
        makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        Self.windows.removeAll { $0 === self }
    }
    override var canBecomeKey: Bool { true }
    override func performKeyEquivalent(with event:NSEvent)->Bool {
        if event.modifierFlags.intersection([.command,.option,.control,.shift]) == .command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with:event)
    }
    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor func showTool<V: View>(_ title: String, content: V) {
    let area = NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 900, height: 640)
    let window = ToolWindow(
        contentRect: .init(x: 0, y: 0, width: min(960, area.width * 0.9), height: min(680, area.height * 0.9)),
        styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = title
    window.minSize = .init(width: 730, height: 420)
    let host = NSHostingView(rootView: content)
    host.sizingOptions = []
    window.contentView = host
    window.center()
    window.present()
    NSApp.activate()
    if !NSApp.isActive { window.orderFrontRegardless() }
}

struct OutputButtons: View {
    let scale: CGFloat
    var isScrollCapture = false
    let render: () -> CGImage?
    @State private var copied = false
    var body: some View {
        HStack {
            Button("精修", systemImage: "slider.horizontal.3") {
                if let image = render() {
                    AppDelegate.openInEditor(image, fileName: ScreenshotOutput.defaultFileName(), isScrollCapture: isScrollCapture)
                }
            }.buttonStyle(ToolButtonStyle(text: true)).keyboardShortcut("e", modifiers: []).help("进入精修 (E)")
            Button("保存", systemImage: "square.and.arrow.down") { if let image = render() { ScreenshotController.shared.save(image, scale: scale) } }
                .buttonStyle(ToolButtonStyle(text: true)).keyboardShortcut("s").help("保存图片 (⌘S)")
            Button(copied ? "已复制" : "复制图片") {
                if let image = render() { copied = ScreenshotOutput.copy(image, scale: scale) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            }.buttonStyle(ToolButtonStyle(primary: true, text: true))
                .keyboardShortcut(.defaultAction).help("复制图片 (↩)")
        }
    }
}

final class Pin: NSImageView {
    var original = CGSize.zero
    var factor: CGFloat = 1
    var scale: CGFloat = 1
    var bitmap: CGImage?
    static func show(_ image: CGImage, scale: CGFloat, rect: CGRect?) {
        let area = NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 900, height: 600)
        let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let view = Pin(frame: CGRect(origin: .zero, size: size))
        view.bitmap = image
        view.scale = scale
        view.original = size
        view.image = NSImage(cgImage: image, size: size)
        view.imageScaling = .scaleProportionallyUpOrDown
        let window = ToolWindow(
            contentRect: rect ?? .init(origin: area.origin, size: size), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = view
        window.backgroundColor = .clear
        window.isOpaque = false
        if rect == nil {
            view.resize(min(1, area.width / size.width, area.height / size.height))
            window.center()
        }
        window.present()
        window.makeFirstResponder(view)
    }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.close() } else { window?.performDrag(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { window?.close() } else { super.keyDown(with: event) }
    }
    override func scrollWheel(with event: NSEvent) {
        guard let window else { return }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.06)
        if event.modifierFlags.contains(.command) {
            window.alphaValue = max(0.12, min(1, window.alphaValue + delta))
        } else {
            resize(max(0.02, min(6, factor * exp(delta))))
        }
    }
    func resize(_ value: CGFloat) {
        guard let frame = window?.frame else { return }
        factor = value
        let w = original.width * value
        let h = original.height * value
        window?.setFrame(CGRect(x: frame.midX - w / 2, y: frame.midY - h / 2, width: w, height: h), display: true)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (i, name) in ["复制", "另存为…", "恢复大小与透明度", "关闭贴图"].enumerated() {
            let item = menu.addItem(withTitle: name, action: #selector(actionItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        return menu
    }
    @objc func actionItem(_ sender: NSMenuItem) {
        guard let bitmap else { return }
        switch sender.tag {
        case 0: ScreenshotOutput.copy(bitmap, scale: scale)
        case 1: ScreenshotController.shared.save(bitmap, scale: scale)
        case 2:
            resize(1)
            window?.alphaValue = 1
        default: window?.close()
        }
    }
}

struct Palette: Sendable {
    var r: Int, g: Int, b: Int, count: Int
    var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
    var color: Color { Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255) }
    func string(_ mode: Int) -> String {
        if mode == 0 { return hex }
        if mode == 1 { return "rgb(\(r), \(g), \(b))" }
        let x = Double(r) / 255
        let y = Double(g) / 255
        let z = Double(b) / 255
        let hi = max(x, y, z)
        let lo = min(x, y, z)
        let delta = hi - lo
        let l = (hi + lo) / 2
        let s = delta == 0 ? 0 : delta / (1 - abs(2 * l - 1))
        let hue = delta == 0 ? 0 : hi == x ? (y - z) / delta : hi == y ? (z - x) / delta + 2 : (x - y) / delta + 4
        return String(format: "hsl(%d, %.0f%%, %.0f%%)", (Int((hue * 60).rounded()) + 360) % 360, s * 100, l * 100)
    }
    static func samples(_ image: CGImage) -> [Palette] {
        let w = min(160, image.width)
        let h = min(160, image.height)
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bins: [Int: Palette] = [:]
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let a = Int(bytes[i + 3])
            if a == 0 { continue }
            let r = Int(bytes[i]) * 255 / a
            let g = Int(bytes[i + 1]) * 255 / a
            let b = Int(bytes[i + 2]) * 255 / a
            let k = (r / 24) * 256 + (g / 24) * 16 + b / 24
            var p = bins[k] ?? Palette(r: 0, g: 0, b: 0, count: 0)
            p.r += r
            p.g += g
            p.b += b
            p.count += 1
            bins[k] = p
        }
        return bins.values.sorted { $0.count > $1.count }.prefix(6).map { p in
            Palette(
                r: p.r / p.count, g: p.g / p.count, b: p.b / p.count,
                count: Int((100 * Double(p.count) / Double(w * h)).rounded()))
        }
    }
}

@MainActor final class PaletteSelection: ObservableObject {
    private let image: CGImage
    @Published var colors: [Palette]
    @Published var mode = 0
    @Published var index = 0
    @Published var message = ""

    init(_ image: CGImage) {
        self.image = image
        colors = Palette.samples(image)
    }

    func sample(x: CGFloat, y: CGFloat) {
        let px = max(0, min(image.width - 1, Int(x * CGFloat(image.width))))
        let py = max(0, min(image.height - 1, Int(y * CGFloat(image.height))))
        guard let pixel = image.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)),
              var p = Palette.samples(pixel).first else { return }
        p.count = -1
        colors = [p] + colors.filter { $0.count >= 0 }
        index = 0
        message = "已取样"
    }

    func move(_ direction: MoveCommandDirection) {
        message = ""
        switch direction {
        case .left: mode = (mode + 2) % 3
        case .right: mode = (mode + 1) % 3
        case .up: index = max(0, index - 1)
        case .down: index = min(max(0, colors.count - 1), index + 1)
        default: break
        }
    }

    func copy() {
        guard colors.indices.contains(index) else { return }
        copyText(colors[index].string(mode))
        message = "已复制 " + colors[index].string(mode)
    }
}

struct PaletteView: View {
    @ObservedObject var model: PaletteSelection
    var useInk: (() -> Void)? = nil
    let close: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            ResultHeader(title: "取色", symbol: "eyedropper", close: close)
            Picker("格式", selection: $model.mode) {
                Text("HEX").tag(0)
                Text("RGB").tag(1)
                Text("HSL").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(model.colors.indices, id: \.self) { i in
                        let p = model.colors[i]
                        HStack(spacing: 4) {
                            Button {
                                model.index = i
                                model.copy()
                            } label: {
                                HStack {
                                    Circle().fill(p.color).frame(width: 19, height: 19)
                                        .overlay(Circle().stroke(.secondary.opacity(0.3)))
                                    Text(p.string(model.mode)).monospaced().lineLimit(1)
                                    Spacer()
                                    Text(p.count < 0 ? "取样" : "\(p.count)%").foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help("复制色值")
                            if let useInk {
                                Button("用作画笔颜色", systemImage: "pencil") {
                                    AppDelegate.documentState?.inkColor = .sampled(p.r * 65536 + p.g * 256 + p.b)
                                    AppDelegate.documentState?.tool = .pen
                                    useInk()
                                }.labelStyle(.iconOnly).buttonStyle(ToolButtonStyle(side: 28)).help("用作画笔颜色")
                            }
                        }.padding(.horizontal, 8).frame(height: 32)
                            .background(model.index == i ? Color.accentColor.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            }
            HStack {
                Text(model.message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("复制色值", action: model.copy).keyboardShortcut(.defaultAction)
            }
        }.padding(12).floatingGlassRoundedRect(cornerRadius: 20)
        .focusable().onMoveCommand { direction in
            model.move(direction)
        }
    }
}
