import KeyboardShortcuts
import MosaicCore
@preconcurrency import ScreenCaptureKit
import SwiftUI

enum Raster {
    static func make(_ w: Int, _ h: Int, draw: (CGContext) -> Void) -> CGImage? {
        guard w > 0, h > 0, w <= 134_217_728 / h,
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        draw(ctx)
        return ctx.makeImage()
    }
    static func trim(_ image: CGImage, _ edit: Trim) -> CGImage? {
        let w = edit.right - edit.left
        let bands = edit.bands
        if bands.count == 1, let band = bands.first {
            if edit.left == 0, w == image.width, band == 0..<image.height { return image }
            return image.cropping(to: CGRect(x: edit.left, y: band.lowerBound, width: w, height: band.count))
        }
        let height = bands.reduce(0) { $0 + $1.count }
        return make(w, height) { ctx in
            var y = height
            for band in bands {
                y -= band.count
                if let part = image.cropping(
                    to: CGRect(x: edit.left, y: band.lowerBound, width: w, height: band.count))
                {
                    ctx.draw(part, in: CGRect(x: 0, y: y, width: w, height: band.count))
                }
            }
        }
    }
}

@MainActor
final class ScrollCapture: ObservableObject {
    static let shared = ScrollCapture()
    @Published var status = ""
    private var panel: NSPanel?
    var active: Bool { panel != nil }
    private var done = false
    private var openingSettings = false
    @Published private(set) var canEnableScrolling = false
    func enableScrolling() {
        guard canEnableScrolling else { return }
        openingSettings = true
        done = true
    }
    private let endKey = KeyboardShortcuts.Name("finishScrolling", initial: .init(.escape))
    private var registered = false
    func finish() { done = true }

    private func target(at point: CGPoint) -> (CGWindowID, CGRect)? {
        guard
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]]
        else { return nil }
        for item in list {
            guard let id = item[kCGWindowNumber as String] as? CGWindowID, Int(id) != panel?.windowNumber,
                let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                frame.contains(point), item[kCGWindowLayer as String] as? Int == 0
            else { continue }
            return (id, frame)
        }
        return nil
    }

    func start(_ region: CaptureRegion) {
        guard panel == nil else { return }
        guard region.rect.height >= 120, region.rect.width >= 64 else {
            NSApp.presentError(ScreenCaptureError.failed("请框选至少 64 × 120 点的滚动正文"))
            return
        }
        done = false
        openingSettings = false
        if !registered {
            KeyboardShortcuts.onKeyDown(for: endKey) { [weak self] in self?.finish() }
            registered = true
        }
        KeyboardShortcuts.enable(endKey)
        // Don't place a system prompt over the selected page or capture Settings.
        let automatic = CGPreflightPostEventAccess()
        canEnableScrolling = !automatic
        status = automatic ? "自动滚动中" : "请向下滚动页面"
        panel = floatingBar(ScrollBar(model: self), near: region.global)
        Task {
            defer {
                KeyboardShortcuts.disable(endKey)
                panel?.orderOut(nil)
                panel = nil
                if openingSettings { ScreenCapture.openAccessibilitySettings() }
            }
            do {
                try await Task.sleep(for: .milliseconds(380))
                if openingSettings { return }
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: false)
                let config = region.configuration()
                let center = CGPoint(x: region.quartz.midX, y: region.quartz.midY)
                guard let (id, frame) = target(at: center) else { throw ScreenCaptureError.failed("选区中心没有可滚动窗口") }
                // Restrict all frames to the same window. System overlays and
                // neighbouring windows must never become part of a long image.
                guard let window = content.windows.first(where: { $0.windowID == id }),
                    let display = content.displays.first(where: { $0.displayID == ScreenCapture.displayID(region.screen) })
                else { throw ScreenCaptureError.failed("目标窗口或显示器已断开") }
                let filter = SCContentFilter(display: display, including: [window])
                @MainActor func unchanged() -> Bool {
                    guard let current = target(at: center) else { return false }
                    return current.0 == id && current.1 == frame
                }
                let first = try await SCScreenshotManager.captureImage(
                    contentFilter: filter, configuration: config)
                let h = first.height
                let w = first.width
                var previous = ScrollMatch.signature(first)
                var movingColumns: Range<Int>?
                var cropVotes = 0
                guard let output = ScrollBuffer(width: w) else { throw ScreenCaptureError.failed("长图过宽") }
                var from = 0
                var last = first
                var misses = 0
                var idle = 0
                var warning = ""
                while !done {
                    guard unchanged() else {
                        warning = "窗口位置或遮挡发生变化"
                        break
                    }
                    if automatic && misses == 0 {
                        // Send one complete pixel gesture. Bare wheel ticks can be
                        // reversed or accelerated by mouse smoothing utilities.
                        func scroll(_ delta: Int32, phase: CGScrollPhase) {
                            let event = CGEvent(
                                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                wheel1: delta, wheel2: 0, wheel3: 0)
                            event?.location = center
                            event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
                            event?.post(tap: .cghidEventTap)
                        }
                        scroll(-Int32(region.rect.height * 0.37), phase: .began)
                        try? await Task.sleep(for: .milliseconds(30))
                        scroll(0, phase: .ended)
                    }
                    try await Task.sleep(for: .milliseconds(automatic ? 480 : 260))
                    if openingSettings { return }
                    guard unchanged() else {
                        warning = "窗口位置或遮挡发生变化"
                        break
                    }
                    var next = try await SCScreenshotManager.captureImage(
                        contentFilter: filter, configuration: config)
                    var rows = ScrollMatch.signature(next)
                    if automatic {
                        // A wheel tick can outlast the first grab, especially at the
                        // rubber-band boundary of a nested scroll view.
                        for _ in 0..<4 {
                            try await Task.sleep(for: .milliseconds(85))
                            guard unchanged() else { break }
                            let settled = try await SCScreenshotManager.captureImage(
                                contentFilter: filter, configuration: config)
                            let result = ScrollMatch.signature(settled)
                            let stable = result == rows
                            rows = result
                            next = settled
                            if stable { break }
                        }
                    }
                    guard unchanged(), next.width == w, next.height == h else {
                        warning = "目标窗口或分辨率发生变化"
                        break
                    }
                    let alignment = await Task.detached(priority: .userInitiated) { [previous, rows] in
                        ScrollMatch.alignment(previous, rows, columns: 48)
                    }.value
                    if openingSettings { return }
                    switch alignment.motion {
                    case .stationary:
                        idle += 1
                        if automatic && idle >= 2 { done = true }
                    case .uncertain:
                        misses += 1
                        if misses >= 3 {
                            warning = "后续画面无法可靠拼接，已保留匹配部分"
                            done = true
                        }
                    case .shift(let d):
                        if canEnableScrolling { canEnableScrolling = false }
                        let total = output.height + h - from + d
                        guard total <= output.maxHeight else {
                            warning = "已达到长图尺寸上限"
                            done = true
                            continue
                        }
                        if cropVotes < 4, let span = ScrollMatch.scrollingColumns(last, next) {
                            if let old = movingColumns {
                                movingColumns =
                                    min(old.lowerBound, span.lowerBound)..<max(old.upperBound, span.upperBound)
                            } else {
                                movingColumns = span
                            }
                            cropVotes += 1
                        }
                        let seam = max(from, alignment.seam)
                        guard d <= seam, seam < h, output.append(last, rows: from..<seam) else {
                            throw ScreenCaptureError.failed("无法拼接画面")
                        }
                        from = seam - d
                        previous = rows
                        last = next
                        idle = 0
                        misses = 0
                        status = "\(automatic ? "自动滚动" : "手动滚动") · \(total) px"
                    }
                }
                panel?.orderOut(nil)
                if openingSettings { return }
                guard output.height > 0 else {
                    throw ScreenCaptureError.failed(
                        warning.isEmpty
                            ? "未检测到滚动，请重新框选正文" : warning.replacingOccurrences(of: "，已保留匹配部分", with: ""))
                }
                guard output.append(last, rows: from..<h), let image = output.finish() else {
                    throw ScreenCaptureError.failed("长图过大")
                }
                showTool(
                    "长截图",
                    content: LongEditor(
                        image: image, scale: region.screen.backingScaleFactor, warning: warning,
                        columns: cropVotes >= 2 ? movingColumns : nil))
            } catch {
                panel?.orderOut(nil)
                if !openingSettings { NSApp.presentError(error) }
            }
        }
    }
}

struct ScrollBar: View {
    @ObservedObject var model: ScrollCapture
    var body: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(model.status).frame(width: model.canEnableScrolling ? nil : 175).monospacedDigit()
            if model.canEnableScrolling {
                Button("启用自动滚动…") { model.enableScrolling() }
                    .buttonStyle(ToolButtonStyle(text: true))
                    .help("结束本次选区，在「\(ScreenCapture.accessibilityPane)」中允许后重新截图")
            }
            Button("完成") { model.finish() }
                .buttonStyle(ToolButtonStyle(primary: true, text: true))
                .help("完成并预览 (Esc)")
        }.fixedSize()
    }
}

struct LongEditor: View {
    let image: CGImage
    let scale: CGFloat
    let warning: String
    @State private var trim: Trim
    @State private var history: [Trim] = []
    @State private var redoStack: [Trim] = []
    @State private var cutting = false
    @State private var zoom = 1.0
    @State private var drag: CGRect?
    init(image: CGImage, scale: CGFloat, warning: String, columns: Range<Int>? = nil) {
        self.image = image
        self.scale = scale
        self.warning = warning
        var initial = Trim(width: image.width, height: image.height)
        if let columns {
            initial.left = columns.lowerBound
            initial.right = columns.upperBound
        }
        _trim = State(initialValue: initial)
    }
    private func commit(_ next: Trim) {
        guard next != trim, next.right - next.left > 4, next.height > 4 else { return }
        history.append(trim)
        redoStack.removeAll()
        trim = next
    }

    var body: some View {
        VStack(spacing: 0) {
            if !warning.isEmpty { Text(warning).foregroundStyle(.orange).padding(6) }
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    let w = trim.right - trim.left
                    let factor = (geo.size.width - 50) / CGFloat(w) * zoom
                    let bands = trim.bands
                    VStack(spacing: 0) {
                        ForEach(bands, id: \.self) { band in
                            if let part = image.cropping(
                                to: CGRect(x: trim.left, y: band.lowerBound, width: w, height: band.count))
                            {
                                Image(decorative: part, scale: 1).resizable().frame(
                                    width: CGFloat(w) * factor, height: CGFloat(band.count) * factor)
                                    .overlay(alignment: .bottom) {
                                        if band != bands.last {
                                            Rectangle().fill(.tint).frame(height: 1)
                                                .allowsHitTesting(false)
                                        }
                                    }
                            }
                        }
                    }.overlay {
                        if let drag {
                            Rectangle().fill(.red.opacity(0.3)).frame(width: drag.width, height: drag.height)
                                .position(x: drag.midX, y: drag.midY)
                        }
                    }
                    .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 2))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2).onChanged { value in
                            let a = value.startLocation
                            let b = value.location
                            let width = CGFloat(w) * factor
                            let height = CGFloat(trim.height) * factor
                            if cutting {
                                drag = CGRect(x: 0, y: min(a.y, b.y), width: width, height: abs(b.y - a.y))
                            } else if a.x < 20 {
                                drag = CGRect(x: 0, y: 0, width: max(0, b.x), height: height)
                            } else if a.x > width - 20 {
                                drag = CGRect(x: b.x, y: 0, width: max(0, width - b.x), height: height)
                            } else if a.y < 20 {
                                drag = CGRect(x: 0, y: 0, width: width, height: max(0, b.y))
                            } else if a.y > height - 20 {
                                drag = CGRect(x: 0, y: b.y, width: width, height: max(0, height - b.y))
                            }
                        }.onEnded { _ in
                            defer { drag = nil }
                            guard let r = drag else { return }
                            var next = trim
                            if cutting {
                                let lo = trim.sourceY(max(0, Int(r.minY / factor)))
                                let hi = trim.sourceY(min(trim.height, Int(r.maxY / factor)))
                                if hi > lo { next.cuts.append(lo..<hi) }
                            } else if r.height == CGFloat(trim.height) * factor {
                                if r.minX == 0 {
                                    next.left += Int(r.width / factor)
                                } else {
                                    next.right -= Int(r.width / factor)
                                }
                            } else if r.minY == 0 {
                                next.top = trim.sourceY(Int(r.height / factor))
                            } else {
                                next.bottom = trim.sourceY(max(0, Int(r.minY / factor)))
                            }
                            commit(next)
                        }
                    )
                    .overlay(alignment: .topTrailing) {
                        // Keep controls outside the image renderer and the crop drag gesture.
                        ForEach(bands.dropLast(), id: \.self) { band in
                            let row = bands.prefix { $0.lowerBound <= band.lowerBound }.reduce(0) { $0 + $1.count }
                            Button("恢复", systemImage: "arrow.uturn.backward") {
                                if let next = trim.restoringSeam(after: band.upperBound) { commit(next) }
                            }
                            .buttonStyle(ToolButtonStyle(side: 30, text: true))
                            .floatingGlassCapsule()
                            .help("恢复此段")
                            .offset(x: -24, y: CGFloat(row) * factor - 15)
                        }
                    }
                    .padding(22)
                }
            }
            HStack(spacing: 6) {
                Text("\(trim.right-trim.left) × \(trim.height)").monospacedDigit()
                    .font(.callout).padding(.leading, 6)
                Slider(value: $zoom, in: 0.2...3).frame(width: 76)
                    .accessibilityLabel("长图缩放").help("调整预览大小")
                ToolDivider()
                Button("剪掉一段", systemImage: "scissors") { cutting.toggle() }
                    .buttonStyle(ToolButtonStyle(selected: cutting, text: true))
                    .accessibilityAddTraits(cutting ? .isSelected : [])
                    .keyboardShortcut("x", modifiers: [])
                    .help(cutting ? "拖选要剪掉的部分，Esc 退出" : "剪掉中间一段 (X)")
                Button("撤销", systemImage: "arrow.uturn.backward") {
                    if let old = history.popLast() { redoStack.append(trim); trim = old }
                }.labelStyle(.iconOnly).buttonStyle(ToolButtonStyle())
                    .disabled(history.isEmpty).keyboardShortcut("z").help("撤销 (⌘Z)")
                Button("重做", systemImage: "arrow.uturn.forward") {
                    if let next = redoStack.popLast() { history.append(trim); trim = next }
                }.labelStyle(.iconOnly).buttonStyle(ToolButtonStyle())
                    .disabled(redoStack.isEmpty).keyboardShortcut("z", modifiers: [.command, .shift])
                    .help("重做 (⇧⌘Z)")
                Menu("恢复") {
                    ForEach(trim.cuts.indices, id: \.self) { i in
                        Button("第 \(i+1) 段 · \(trim.cuts[i].count) px") {
                            var next = trim
                            next.cuts.remove(at: i)
                            commit(next)
                        }
                    }
                    Button("恢复原宽") {
                        var next = trim
                        next.left = 0
                        next.right = image.width
                        commit(next)
                    }.disabled(trim.left == 0 && trim.right == image.width)
                    Button("原图") { commit(Trim(width: image.width, height: image.height)) }
                }.menuStyle(.borderlessButton).fixedSize()
                ToolDivider()
                OutputButtons(scale: scale, isScrollCapture: true) { Raster.trim(image, trim) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .floatingGlassCapsule().padding(10)
        }.onExitCommand { cutting = false }
    }
}
