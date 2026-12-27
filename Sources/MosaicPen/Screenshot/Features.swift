import KeyboardShortcuts
import MosaicCore
import SwiftUI
import simd

/// Standard actions use SF Symbols. The automatic mask is the same six tiles
/// and sparkle in the editor, capture strip, shortcuts and guide on both platforms.
enum FeatureIcon: ExpressibleByStringLiteral {
    case system(String)
    case redact

    init(stringLiteral value: String) { self = .system(value) }

    @MainActor @ViewBuilder
    func image(size: CGFloat = 16) -> some View {
        switch self {
        case .system(let symbol):
            Image(systemName: symbol)
        case .redact:
            AutoRedactGlyph().fill(.foreground).frame(width: size, height: size)
        }
    }
}

private struct AutoRedactGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        let origin = CGPoint(x: rect.midX - 12 * unit, y: rect.midY - 12 * unit)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * unit, y: origin.y + y * unit)
        }
        var path = Path()
        for row in 0..<3 {
            for column in 0...row {
                let tile = CGRect(origin: point(2 + 7 * CGFloat(column), 3 + 7 * CGFloat(row)),
                                  size: CGSize(width: 4 * unit, height: 4 * unit))
                path.addRoundedRect(in: tile, cornerSize: CGSize(width: unit, height: unit))
            }
        }
        path.addLines([point(18, 1), point(19.6, 5.4), point(24, 7), point(19.6, 8.6),
                       point(18, 13), point(16.4, 8.6), point(12, 7), point(16.4, 5.4)])
        path.closeSubpath()
        return path
    }
}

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
        case .redact: AppShortcutAction.autoDetect.title
        case .ocr: AppShortcutAction.extractText.title
        case .translate: AppShortcutAction.translateImage.title
        case .palette: AppShortcutAction.pickColors.title
        case .pin: "贴图"
        case .scroll: "长截图"
        case .record: "录屏"
        case .edit: "精修"
        }
    }
    var icon: FeatureIcon {
        switch self {
        case .redact: .redact
        case .ocr: "text.viewfinder"
        case .translate: "character.bubble"
        case .palette: "eyedropper"
        case .pin: "pin"
        case .scroll: "arrow.up.and.down.text.horizontal"
        case .record: "record.circle"
        case .edit: "slider.horizontal.3"
        }
    }
    @MainActor var label: some View {
        Label { Text(title) } icon: { icon.image() }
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
    fileprivate var compactTitle: String { self == .translate ? "翻译" : title }
}

struct FeatureSettings: View {
    let store: ShortcutStore
    @State private var keys = Feature.allCases.map(\.key)
    @State private var listening: Feature?
    @State private var monitor: Any?
    @State private var message: String?
    @State private var globalDefaults = false
    private let globals: [KeyboardShortcuts.Name] = [.screenshot, .translateSelection]
    private func refreshGlobals() {
        globalDefaults = globals.allSatisfy { KeyboardShortcuts.getShortcut(for: $0) == $0.initialShortcut }
    }
    private func resetKeys() {
        stop()
        NSApp.keyWindow?.makeFirstResponder(nil)
        KeyboardShortcuts.reset(globals)
        for feature in Feature.allCases {
            UserDefaults.standard.removeObject(forKey: "capture.key." + feature.rawValue)
        }
        store.resetAll()
        keys = Feature.allCases.map(\.rawValue)
        refreshGlobals()
    }
    private let pairs: [[Feature]] = [
        [.ocr, .translate], [.redact, .palette], [.pin, .scroll], [.record, .edit],
    ]
    var body: some View {
        Form {
            Section {
                LabeledContent("截图 / 录屏") { GlobalShortcutField(name: .screenshot, changed: refreshGlobals) }
                LabeledContent("划词翻译") { GlobalShortcutField(name: .translateSelection, changed: refreshGlobals) }
            } header: {
                HStack {
                    Text("全局快捷键")
                    Spacer()
                    Button("恢复默认", action: resetKeys).buttonStyle(.link).font(.callout)
                        .disabled(globalDefaults && !store.hasCustomShortcuts && keys == Feature.allCases.map(\.rawValue))
                        .accessibilityLabel("恢复全部默认快捷键")
                }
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
                Text("截图功能键")
            } footer: {
                if let message {
                    Text(message).foregroundStyle(.orange)
                } else if listening != nil {
                    Text("按键替换，⌫ 清空，Esc 取消")
                }
            }
        }
        .frame(height: 424)
        .onAppear { refreshGlobals() }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }
    func cell(_ feature: Feature) -> some View {
        let active = listening == feature
        let key = keys[Feature.allCases.firstIndex(of: feature)!].uppercased()
        return HStack {
            feature.icon.image().frame(width: 20).foregroundStyle(.secondary)
            Text(feature.compactTitle)
            Spacer()
            Button {
                if active { stop() } else { begin(feature) }
            } label: {
                Text(active ? "…" : (key.isEmpty ? "—" : key))
                    .font(.system(size: 13, weight: .semibold, design: .rounded)).frame(width: 38, height: 23)
            }.buttonStyle(.bordered).tint(active ? Color.accentColor : nil)
                .accessibilityLabel(feature.title)
                .accessibilityValue(active ? "等待输入" : (key.isEmpty ? "未设置" : key))
                .accessibilityHint("按键替换，⌫ 清空，Esc 取消")
                .help("按新键替换，⌫ 清空，Esc 取消")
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
            if event.isARepeat { return nil }
            if event.keyCode == 53 {
                stop()
                return nil
            }
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                stop()
                return event
            }
            if event.keyCode == 51 || event.keyCode == 117 {
                assign("", to: feature)
                return nil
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
            if let tool = ["b": "画笔", "v": "箭头", "m": "打码笔", "x": "橡皮擦"][key] {
                message = "已用于" + tool
                return nil
            }
            assign(key, to: feature)
            return nil
        }
    }
    private func assign(_ key: String, to feature: Feature) {
        if let action = feature.editorAction,
           let conflict = store.setCombo(ShortcutCombo(key: key), for: action) {
            message = "已用于" + conflict.title
            return
        }
        keys[Feature.allCases.firstIndex(of: feature)!] = key
        UserDefaults.standard.set(key, forKey: "capture.key." + feature.rawValue)
        stop()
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

@MainActor final class ToolWindow: NSPanel, NSWindowDelegate {
    private static var windows: [ToolWindow] = []
    func present() {
        delegate = self
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        Self.windows.append(self)
        orderFrontRegardless()
        makeKey()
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

@MainActor func capturePreview<V: View>(_ title: String, content: V) -> ToolWindow {
    let area = NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 900, height: 640)
    // Auto-scroll can finish long after the shortcut. A nonactivating panel can
    // receive Return and E even while the browser remains the active app.
    let window = ToolWindow(
        contentRect: .init(x: 0, y: 0, width: min(960, area.width * 0.9), height: min(680, area.height * 0.9)),
        styleMask: [.titled, .resizable, .closable, .miniaturizable, .nonactivatingPanel], backing: .buffered, defer: false)
    window.title = title
    window.minSize = .init(width: 730, height: 420)
    let host = NSHostingView(rootView: content)
    host.sizingOptions = []
    window.contentView = host
    window.center()
    return window
}

struct OutputButtons: View {
    enum Destination { case editor, export }
    let scale: CGFloat
    var isScrollCapture = false
    let render: (Destination) -> CGImage?
    @State private var copied = false
    var body: some View {
        HStack {
            Button("精修", systemImage: "slider.horizontal.3") {
                if let image = render(.editor) {
                    AppDelegate.openInEditor(image, fileName: ScreenshotOutput.defaultFileName(), isScrollCapture: isScrollCapture)
                }
            }.buttonStyle(ToolButtonStyle(text: true)).keyboardShortcut("e", modifiers: []).help("进入精修 (E)")
            Button("保存", systemImage: "square.and.arrow.down") { if let image = render(.export) { ScreenshotController.shared.save(image, scale: scale) } }
                .buttonStyle(ToolButtonStyle(text: true)).keyboardShortcut("s").help("保存图片 (⌘S)")
            Button(copied ? "已复制" : "复制图片") {
                if let image = render(.export) { copied = ScreenshotOutput.copy(image, scale: scale) }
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
    let r: Int, g: Int, b: Int
    var percent: Float?
    var share: String {
        guard let percent else { return "取样" }
        let n = Int((percent * 10).rounded())
        if n == 0 { return "<0.1%" }
        return n % 10 == 0 ? "\(n / 10)%" : "\(n / 10).\(n % 10)%"
    }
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
    private static let linear: [Float] = (0..<256).map {
        let x = Float($0) / 255
        return x <= 0.04045 ? x / 12.92 : powf((x + 0.055) / 1.055, 2.4)
    }

    private var oklab: SIMD3<Float> {
        let rgb = SIMD3(Self.linear[r], Self.linear[g], Self.linear[b])
        let l = cbrtf(dot(rgb, SIMD3(0.41222146, 0.53633255, 0.051445995)))
        let m = cbrtf(dot(rgb, SIMD3(0.2119035, 0.6806995, 0.10739696)))
        let s = cbrtf(dot(rgb, SIMD3(0.08830246, 0.28171885, 0.6299787)))
        let v = SIMD3(l, m, s)
        return SIMD3(dot(v, SIMD3(0.21045426, 0.7936178, -0.004072047)),
                     dot(v, SIMD3(1.9779985, -2.4285922, 0.4505937)),
                     dot(v, SIMD3(0.025904037, 0.78277177, -0.80867577)))
    }

    private static func axis(_ size: Int, budget: Int) -> Int {
        if size <= budget { return size }
        for count in stride(from: budget, through: 1, by: -1) {
            var a = size, b = count
            while b > 0 { (a, b) = (b, a % b) }
            if a == 1 { return count }
        }
        return 1
    }

    /// Match Windows' bounded sampling grid and coverage-weighted OKLab
    /// clustering. Pick a real pixel, not a synthetic average of the cluster.
    static func samples(_ image: CGImage) -> [Palette] {
        let budget = 65_536
        let nx = Int(sqrt(Double(budget) * Double(image.width) / Double(image.height)))
        let w = axis(image.width, budget: min(budget, max(1, nx)))
        let h = axis(image.height, budget: budget / w)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bins: [Int: (color: Palette, weight: Float)] = [:]
        var total: Float = 0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let a = Int(bytes[i + 3])
            guard a != 0 else { continue }
            func channel(_ offset: Int) -> Int { min(255, (Int(bytes[i + offset]) * 255 + a / 2) / a) }
            let r = channel(0), g = channel(1), b = channel(2)
            let color = Palette(r: r, g: g, b: b)
            if w * h == 1 { return [Palette(r: r, g: g, b: b, percent: 100)] }
            let bin = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            bins[bin, default: (color, 0)].weight += Float(a)
            total += Float(a)
        }
        let points = bins.keys.sorted().map { key in
            let bin = bins[key]!
            return (rgb: bin.color, weight: bin.weight, lab: bin.color.oklab)
        }
        guard let first = points.reversed().max(by: { $0.weight < $1.weight }) else { return [] }
        var centers = [first.lab]
        var distances = [Float](repeating: .infinity, count: points.count)
        while centers.count < 6 {
            let last = centers.last!
            var best: Float = 0
            var next: SIMD3<Float>?
            for i in points.indices {
                distances[i] = min(distances[i], simd_distance_squared(last, points[i].lab))
                let score = distances[i] * sqrtf(points[i].weight)
                if distances[i] > 0.0625 * 0.0625 && score > best {
                    best = score
                    next = points[i].lab
                }
            }
            guard let next else { break }
            centers.append(next)
        }
        func nearest(_ lab: SIMD3<Float>) -> (Int, Float) {
            var index = 0, best = Float.infinity
            for i in centers.indices {
                let d = simd_distance_squared(lab, centers[i])
                if d < best { index = i; best = d }
            }
            return (index, best)
        }
        for _ in 0..<4 {
            var sums = [SIMD4<Float>](repeating: .zero, count: centers.count)
            for p in points { sums[nearest(p.lab).0] += SIMD4(p.lab, 1) * p.weight }
            let previous = centers
            centers.removeAll(keepingCapacity: true)
            for sum in sums where sum.w > 0 {
                let c = SIMD3(sum.x, sum.y, sum.z) / sum.w
                if centers.allSatisfy({ simd_distance_squared(c, $0) > 0.045 * 0.045 }) { centers.append(c) }
            }
            if previous == centers { break }
        }
        var rows = centers.map { _ in (weight: Float(0), best: Float.infinity, color: first.rgb) }
        for p in points {
            let (i, d) = nearest(p.lab)
            rows[i].weight += p.weight
            if d < rows[i].best { rows[i].best = d; rows[i].color = p.rgb }
        }
        return rows.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }.map { row in
            var p = row.color
            p.percent = row.weight * 100 / total
            return p
        }
    }
}

@MainActor @Observable final class PaletteSelection {
    private let image: CGImage
    var colors: [Palette]
    var mode = 0
    var index = 0
    var copied: String?
    var picking = false

    init(_ image: CGImage) {
        self.image = image
        colors = Palette.samples(image)
    }

    func sample(x: CGFloat, y: CGFloat) {
        picking = false
        let px = max(0, min(image.width - 1, Int(x * CGFloat(image.width))))
        let py = max(0, min(image.height - 1, Int(y * CGFloat(image.height))))
        guard let pixel = image.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)),
              var p = Palette.samples(pixel).first else { return }
        p.percent = nil
        colors = [p] + colors.filter { $0.percent != nil }
        index = 0
        copied = nil
    }

    func move(_ direction: MoveCommandDirection) {
        copied = nil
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
        let value = colors[index].string(mode)
        copyText(value)
        copied = value
    }
}

struct PaletteView: View {
    @Bindable var model: PaletteSelection
    var useInk: ((Palette) -> Void)? = nil
    var pick: (() -> Void)? = nil
    let close: () -> Void

    @State private var hovered: Int?
    private static let rowHeight: CGFloat = 32

    var body: some View {
        VStack(spacing: 8) {
            ResultHeader(title: "图片主色", symbol: "paintpalette", pick: pick, close: close)
            Picker("格式", selection: $model.mode) {
                Text("HEX").tag(0)
                Text("RGB").tag(1)
                Text("HSL").tag(2)
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: model.mode) { model.copied = nil }
            if model.colors.isEmpty {
                Text("未找到可见颜色").foregroundStyle(.secondary).padding(.vertical)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.colors.indices, id: \.self) { i in
                            row(model.colors[i], at: i)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: CGFloat(model.colors.count) * Self.rowHeight)
            }
        }
        .padding(12)
        .floatingGlassRoundedRect(cornerRadius: 20, textPanel: true)
        .focusable().onMoveCommand { model.move($0) }
        .onKeyPress(.return) { model.copy(); return .handled }
        .task(id: model.copied) {
            guard model.copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.3)); model.copied = nil } catch {}
        }
    }

    private func row(_ color: Palette, at index: Int) -> some View {
        let selected = model.index == index
        let value = color.string(model.mode)
        return HStack(spacing: 2) {
            Button {
                model.index = index
                model.copy()
            } label: {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 5).fill(color.color).frame(width: 20, height: 20)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.35), lineWidth: 0.5))
                    Text(value).font(.system(.callout, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.86)
                    Spacer(minLength: 2)
                    if selected, model.copied == value {
                        Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("已复制")
                    } else {
                        Text(color.share)
                            .font(.callout.monospacedDigit()).foregroundStyle(Color.primary.opacity(0.82))
                    }
                }
                .frame(height: Self.rowHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("复制 " + value)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if let useInk {
                Button("用作画笔或箭头颜色", systemImage: "pencil") { useInk(color) }
                    .labelStyle(.iconOnly).buttonStyle(ToolButtonStyle(side: 28))
                    .help("用于画笔或箭头").accessibilityValue(value)
            }
        }
        .padding(.leading, 8).padding(.trailing, useInk == nil ? 8 : 2)
        .background(selected ? Color.accentColor.opacity(0.13) :
                    Color.primary.opacity(hovered == index ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 8))
        .onHover { inside in
            if inside { hovered = index }
            else if hovered == index { hovered = nil }
        }
    }
}
