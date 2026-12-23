@preconcurrency import AVFoundation
import AppKit
import MosaicCore
@preconcurrency import ScreenCaptureKit
import SwiftUI

@MainActor struct CaptureRegion {
    let screen: NSScreen
    let rect: CGRect
    let windowID: CGWindowID?
    var global: CGRect { rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY) }
    var quartz: CGRect {
        CGRect(
            x: global.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - global.maxY, width: rect.width,
            height: rect.height)
    }

    func filter(_ content: SCShareableContent, excluding ids: [Int]) throws -> SCContentFilter {
        guard let display = content.displays.first(where: { $0.displayID == ScreenCapture.displayID(screen) })
        else {
            throw ScreenCaptureError.failed("显示器已断开")
        }
        return SCContentFilter(
            display: display, excludingWindows: content.windows.filter { ids.contains(Int($0.windowID)) })
    }

    func configuration() -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int((rect.width * screen.backingScaleFactor).rounded())
        c.height = Int((rect.height * screen.backingScaleFactor).rounded())
        c.sourceRect = CGRect(
            x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        c.showsCursor = false
        c.colorSpaceName = CGColorSpace.sRGB
        return c
    }
}

/// SwiftUI's segmented picker keeps its intrinsic width on macOS even inside
/// a fixed-width frame. Use the native control to align both sets of segments.
private struct RecordingSegments: NSViewRepresentable {
    let title: String
    @Binding var selection: Int
    let options: [(Int, String)]

    func makeCoordinator() -> Coordinator { Coordinator($selection, values: options.map(\.0)) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: options.map(\.1), trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.pick(_:)))
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(title)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        control.selectedSegment = options.firstIndex(where: { $0.0 == selection }) ?? -1
    }

    @MainActor final class Coordinator: NSObject {
        let selection: Binding<Int>
        let values: [Int]
        init(_ selection: Binding<Int>, values: [Int]) {
            self.selection = selection
            self.values = values
        }
        @objc func pick(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            if values.indices.contains(index) { selection.wrappedValue = values[index] }
        }
    }
}

struct RecordingSettings: View {
    @AppStorage("movie.size") var resolution = 1080
    @AppStorage("movie.rate") var rate = 30
    @AppStorage("movie.hevc") var hevc = true
    @AppStorage("movie.sound") var sound = 1
    @AppStorage("movie.pointer") var pointer = 1
    @AppStorage("movie.delay") var delay = 0
    @AppStorage("movie.path") var folder = ""
    static var directory: URL {
        if let path = UserDefaults.standard.string(forKey: "movie.path"), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let rog = URL(fileURLWithPath: "/Volumes/ROG/个人资料")
        if FileManager.default.isWritableFile(atPath: rog.path)
            || UserDefaults.standard.bool(forKey: "movie.useROG")
        {
            return rog.appendingPathComponent("影片/猫猫藏藏")
        }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent(
            "猫猫藏藏")
    }
    private var estimate: Int {
        let profile = VideoProfile(
            width: 2560, height: 1440, resolution: resolution, rate: rate, refresh: 120, hevc: hevc)
        return ((profile.bitrate + (sound == 0 ? 0 : 96_000)) * 60 + 4_000_000) / 8_000_000
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("分辨率") {
                    RecordingSegments(title: "分辨率", selection: $resolution,
                                      options: [(720, "720p"), (1080, "1080p"), (1440, "2K")])
                        .frame(width: 240)
                        .help("最高 2560 × 1440，较小选区保持原分辨率")
                }
                LabeledContent("帧率") {
                    RecordingSegments(title: "帧率", selection: $rate,
                                      options: [(30, "30 fps"), (60, "60 fps"), (120, "120 fps")])
                        .frame(width: 240)
                        .help("实际帧率受显示器刷新率和编码性能限制")
                }
                Picker("编码", selection: $hevc) {
                    Text("HEVC（体积小）").tag(true)
                    Text("H.264（兼容性高）").tag(false)
                }
            } header: {
                HStack {
                    Text("画质")
                    Spacer()
                    Text("全屏约 \(estimate) MB/分钟").monospacedDigit().font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("录制选项") {
                Picker("声音", selection: $sound) {
                    Text("静音").tag(0)
                    Text("系统声音").tag(1)
                    if #available(macOS 15, *) {
                        Text("麦克风").tag(2)
                        Text("系统声音与麦克风").tag(3)
                    }
                }
                Picker("鼠标指针", selection: $pointer) {
                    Text("隐藏").tag(0)
                    Text("显示").tag(1)
                    if #available(macOS 15, *) { Text("显示指针与点击效果").tag(2) }
                }
                Picker("倒计时", selection: $delay) {
                    Text("关闭").tag(0)
                    ForEach([3, 5, 10], id: \.self) { Text("\($0) 秒").tag($0) }
                }
            }
            Section {
                LabeledContent("保存到") { folderMenu }
            } footer: {
                Text("录制结束后自动复制 MP4 文件。")
            }
        }.frame(height: 462)
    }

    private var folderMenu: some View {
        let url = folder.isEmpty ? Self.directory : URL(fileURLWithPath: folder)
        return Menu {
            Button("选择文件夹…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.directoryURL = url
                if panel.runModal() == .OK, let choice = panel.url { folder = choice.path }
            }
            Button("在访达中打开") {
                do {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(url)
                } catch { NSApp.presentError(error) }
            }
            Divider()
            Button("恢复默认位置") { folder = "" }.disabled(folder.isEmpty)
        } label: {
            Label(url.lastPathComponent, systemImage: "folder")
                .lineLimit(1).truncationMode(.middle)
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(url.path)
        .accessibilityLabel("保存位置，\(url.path)")
    }
}

@MainActor
final class Recorder: ObservableObject {
    static let shared = Recorder()
    @Published var active = false
    @Published var paused = false
    @Published var label = ""
    @Published var running = false
    @Published var scope = ""
    @Published var finishing = false
    private var confirmation: NSPanel?
    private var stream: SCStream?
    private var sink: MovieSink?
    private var bar: NSPanel?
    private var border: NSPanel?
    private var job: Task<Void, Never>?
    private var destination: URL?
    @Published private(set) var waiting = false

    func toggle(_ region: CaptureRegion) {
        if active {
            stop()
            return
        }
        confirmation?.orderOut(nil)
        confirmation = nil
        active = true
        paused = false
        waiting = false
        label = "正在准备…"
        scope = region.windowID != nil ? "窗口" :
            region.rect == CGRect(origin: .zero, size: region.screen.frame.size) ? "全屏" : "区域"
        let panel = floatingBar(RecordingBar(model: self), near: region.global)
        bar = panel
        let frame = NSPanel(
            contentRect: region.global, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
            defer: false)
        frame.backgroundColor = .clear
        frame.isOpaque = false
        frame.ignoresMouseEvents = true
        frame.level = .floating
        frame.hidesOnDeactivate = false
        frame.contentView?.wantsLayer = true
        frame.contentView?.layer?.borderWidth = 2
        frame.contentView?.layer?.borderColor = NSColor.systemRed.cgColor
        frame.orderFrontRegardless()
        border = frame
        job = Task {
            do { try await start(region) } catch {
                await cleanup()
                if !(error is CancellationError) { NSApp.presentError(error) }
            }
        }
    }

    private func start(_ region: CaptureRegion) async throws {
        let prefs = UserDefaults.standard
        var sound = prefs.object(forKey: "movie.sound") == nil ? 1 : prefs.integer(forKey: "movie.sound") & 3
        var pointer = prefs.object(forKey: "movie.pointer") == nil ? 1 : prefs.integer(forKey: "movie.pointer")
        if #unavailable(macOS 15) { sound &= 1; pointer = min(pointer, 1) }
        if sound & 2 != 0 {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw ScreenCaptureError.failed("请在系统设置中允许麦克风访问")
            }
        }
        for seconds in (0..<max(0, min(10, prefs.integer(forKey: "movie.delay")))).reversed() {
            label = "\(seconds+1) 秒后开始"
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let config = region.configuration()
        let filter: SCContentFilter
        var owner: NSRunningApplication?
        if let id = region.windowID {
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw ScreenCaptureError.failed("窗口已关闭")
            }
            if let pid = window.owningApplication?.processID {
                owner = NSRunningApplication(processIdentifier: pid)
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            config.sourceRect = .zero
            config.ignoreShadowsSingleWindow = true
            config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
            config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
        } else {
            let ids = [bar, border].compactMap { $0?.windowNumber }
            guard ids.allSatisfy({ id in content.windows.contains { Int($0.windowID) == id } }) else {
                throw ScreenCaptureError.failed("未能从画面排除录制控件，请重试")
            }
            filter = try region.filter(content, excluding: ids)
        }
        let hevc = prefs.object(forKey: "movie.hevc") == nil || prefs.bool(forKey: "movie.hevc")
        let profile = VideoProfile(
            width: config.width, height: config.height, resolution: prefs.integer(forKey: "movie.size"),
            rate: prefs.integer(forKey: "movie.rate"), refresh: region.screen.maximumFramesPerSecond, hevc: hevc)
        profile.configure(config, refresh: region.screen.maximumFramesPerSecond,
                          window: region.windowID != nil, pointer: pointer, sound: sound)
        try Task.checkCancellation()
        let folder = RecordingSettings.directory
        if folder.path.hasPrefix("/Volumes/ROG/") {
            guard FileManager.default.isWritableFile(atPath: "/Volumes/ROG/个人资料") else {
                throw ScreenCaptureError.failed("ROG 不可用，请连接磁盘或在设置中选择保存位置")
            }
            if prefs.string(forKey: "movie.path")?.isEmpty != false { prefs.set(true, forKey: "movie.useROG") }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = ScreenshotOutput.defaultFileName().replacingOccurrences(of: "截图", with: "录屏").dropLast(4)
        let url = folder.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6)).mp4")
        destination = url
        let sink = try MovieSink(url: url, profile: profile, hevc: hevc, sound: sound) { reason in
            Task { @MainActor in
                if self.destination == url { self.stop(reason: reason) }
            }
        }
        self.sink = sink
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        self.stream = stream
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        if config.capturesAudio { try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue) }
        if #available(macOS 15, *), config.captureMicrophone {
            try stream.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.queue)
        }
        try await stream.startCapture()
        try Task.checkCancellation()
        running = true
        while !Task.isCancelled {
            let progress = await sink.progress()
            guard !Task.isCancelled else { break }
            let waitingForFrame = progress.seconds == nil || progress.suspended
            if waiting != waitingForFrame { waiting = waitingForFrame }
            let newLabel = progress.seconds.map { String(format: "%02d:%02d", $0 / 60, $0 % 60) } ?? "等待画面"
            if newLabel != label { label = newLabel }
            if let id = region.windowID {
                // WindowServer can omit a minimized window or one on another
                // Space. Visibility only controls the outline. Keep the original
                // desktop-independent stream and time base, never fall back to
                // capturing the desktop or a different window with the same name.
                if owner?.isTerminated == true { stop(); return }
                let front = owner?.isActive ?? true
                let windows = front ? CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] : nil
                if let info = windows?.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }),
                   info[kCGWindowNumber as String] as? CGWindowID == id,
                   let dict = info[kCGWindowBounds as String] as? NSDictionary,
                   let rect = CGRect(dictionaryRepresentation: dict), !rect.isEmpty {
                    let frame = CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - rect.maxY,
                                       width: rect.width, height: rect.height)
                    if border?.frame != frame { border?.setFrame(frame, display: true) }
                    if border?.isVisible == false { border?.orderFrontRegardless() }
                } else if border?.isVisible == true {
                    border?.orderOut(nil)
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    func pause() {
        guard running, !finishing else { return }
        paused.toggle()
        sink?.pause(paused)
    }

    func stop(reason: String? = nil) {
        guard active, !finishing else { return }
        finishing = true
        label = "正在结束…"
        job?.cancel()
        guard running else { return }
        Task {
            try? await stream?.stopCapture()
            stream = nil
            do {
                let warning = try await sink?.finish()
                if let url = destination {
                    NSPasteboard.general.clearContents()
                    let copied = NSPasteboard.general.writeObjects([url as NSURL])
                    if let frame = bar?.frame {
                        let panel = floatingBar(
                            Button(
                                copied ? "已复制录屏 · 在访达中显示" : "已保存，复制失败 · 在访达中显示",
                                systemImage: copied ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            ) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }.buttonStyle(ToolButtonStyle(text: true)), near: frame)
                        confirmation = panel
                        Task { [weak panel] in
                            try? await Task.sleep(for: .seconds(5))
                            panel?.orderOut(nil)
                            if self.confirmation === panel { self.confirmation = nil }
                        }
                    }
                }
                await cleanup()
                if let reason { NSApp.presentError(ScreenCaptureError.failed("录制中断，已保存。\(reason)")) }
                else if let warning { NSApp.presentError(ScreenCaptureError.failed(warning)) }
            } catch {
                await cleanup()
                NSApp.presentError(error)
            }
        }
    }

    private func cleanup() async {
        if let stream { try? await stream.stopCapture() }
        if !running, let sink { _ = try? await sink.finish() }
        if let destination, (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
            try? FileManager.default.removeItem(at: destination)
        }
        stream = nil
        sink = nil
        destination = nil
        bar?.orderOut(nil)
        border?.orderOut(nil)
        bar = nil
        border = nil
        active = false
        running = false
        finishing = false
    }
}

@MainActor
func floatingBar<Content: View>(_ content: Content, near rect: CGRect) -> NSPanel {
    let panel = NSPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: content
        .environment(\.tracksInactivePanel, true)
        .padding(.horizontal, 12).padding(.vertical, 6).floatingGlassCapsule())
    panel.contentView = host
    panel.level = .statusBar
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    func overlap(_ screen: NSScreen) -> CGFloat {
        let intersection = screen.frame.intersection(rect)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }
    let area = NSScreen.screens.max { overlap($0) < overlap($1) }?.visibleFrame ?? rect
    let size = host.fittingSize
    panel.setFrame(
        CGRect(
            x: max(area.minX, min(rect.midX - size.width / 2, area.maxX - size.width)),
            y: min(area.maxY - size.height, max(area.minY, rect.minY - size.height - 6)), width: size.width,
            height: size.height), display: true)
    panel.orderFrontRegardless()
    return panel
}

struct RecordingBar: View {
    @ObservedObject var model: Recorder
    var body: some View {
        HStack {
            Circle().fill(model.paused || model.waiting ? .orange : .red).frame(width: 10, height: 10)
                .help(model.paused ? "已暂停" : model.waiting ? "等待画面，恢复窗口后继续" : "录制中")
            Text(model.running && !model.finishing ? model.scope + "  " + model.label : model.label)
                .monospacedDigit().frame(width: 104)
            ToolDivider()
            Button(model.paused ? "继续" : "暂停", systemImage: model.paused ? "play.fill" : "pause.fill") {
                model.pause()
            }
            .buttonStyle(ToolButtonStyle(selected: model.paused, text: true))
            .disabled(!model.running)
            .help(model.paused ? "继续录制" : "暂停录制")
            Button(model.running ? "完成" : "取消") { model.stop() }
                .buttonStyle(ToolButtonStyle(primary: model.running, text: true))
                .help(model.running ? "保存并复制 MP4 文件" : "取消录制")
        }.disabled(model.finishing).fixedSize()
    }
}
