import AppKit
import KeyboardShortcuts
import MosaicCore
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

extension KeyboardShortcuts.Name {
    static let translateSelection = Self("translateSelection", initial:.init(.d,modifiers:[.control,.option]))
    /// Global: works while any app is in front. F1 by default, like Snipaste / PixPin.
    static let screenshot = Self("screenshot", initial: .init(.f1))
}

/// One display, frozen at the moment the shortcut was pressed.
struct FrozenScreen {
    let screen: NSScreen
    let image: CGImage
    /// Pixels per point of this capture.
    let scale: CGFloat
    /// Windows on this screen, front to back, in the screen's local coordinates (bottom-left origin).
    let windows: [(CGRect, CGWindowID)]
}

enum ScreenCaptureError: LocalizedError {
    case noPermission
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noPermission: "需要「屏幕录制」权限才能截图"
        case .failed(let reason): "截图失败：\(reason)"
        }
    }
}

@MainActor
enum ScreenCapture {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    // System Settings can show the bundle filename even for a localized app.
    static var permissionAppName: String {
        if #available(macOS 27, *) {
            let url = Bundle.main.bundleURL
            return url.pathExtension == "app" ? url.lastPathComponent : "CatHide.app"
        }
        return "猫猫藏藏"
    }

    static var accessibilityPane: String {
        if #available(macOS 27, *) { return "设备控制和数据访问" }
        return "辅助功能"
    }

    /// Shows the system prompt the first time; afterwards macOS only lists the app in Settings.
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    @discardableResult
    static func openPermissionSettings() -> Bool {
        openPrivacyPane("ScreenCapture")
    }

    static func openAccessibilitySettings() {
        if !AXIsProcessTrusted() { _ = CGRequestPostEventAccess() }
        if !openPrivacyPane("Accessibility") {
            let alert = NSAlert()
            alert.messageText = "请在「系统设置」中允许访问"
            alert.informativeText = "「\(accessibilityPane)」→ \(permissionAppName)"
            alert.runModal()
        }
    }

    private static func openPrivacyPane(_ pane: String) -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") else { return false }
        return NSWorkspace.shared.open(url)
    }

    /// Displays as ScreenCaptureKit sees them. Asking for them is the slow part of a capture
    /// (about 0.1–0.2 s), so they are fetched ahead of time and kept until the screens change.
    private static var cachedDisplays: [SCDisplay]?
    private static var screenObserver: NSObjectProtocol?

    /// Called at launch so the first F1 is as quick as the later ones.
    static func warmUp() {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { cachedDisplays = nil }
            }
        }
        guard hasPermission, cachedDisplays == nil else { return }
        Task { _ = try? await displays() }
    }

    private static func displays(refresh: Bool = false) async throws -> [SCDisplay] {
        if !refresh, let cachedDisplays { return cachedDisplays }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedDisplays = content.displays
        return content.displays
    }

    /// Captures every display. Window bounds are read first, before our own overlay exists.
    static func freezeAllScreens() async throws -> [FrozenScreen] {
        guard hasPermission else { throw ScreenCaptureError.noPermission }
        let windowRects = visibleWindowRects()
        var displays: [SCDisplay]
        do {
            displays = try await Self.displays()
            let wanted = Set(NSScreen.screens.compactMap(displayID))
            if !wanted.isSubset(of: Set(displays.map(\.displayID))) {
                displays = try await Self.displays(refresh: true)
            }
        } catch {
            throw ScreenCaptureError.failed(error.localizedDescription)
        }

        var result: [FrozenScreen] = []
        for screen in NSScreen.screens {
            guard let id = displayID(screen),
                  let display = displays.first(where: { $0.displayID == id }) else { continue }
            let scale = screen.backingScaleFactor
            let config = SCStreamConfiguration()
            config.width = Int((screen.frame.width * scale).rounded())
            config.height = Int((screen.frame.height * scale).rounded())
            config.showsCursor = false
            config.captureResolution = .best
            config.colorSpaceName = CGColorSpace.sRGB
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let image: CGImage
            do {
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                throw ScreenCaptureError.failed(error.localizedDescription)
            }
            let local = windowRects.compactMap { rect, id -> (CGRect,CGWindowID)? in
                let clipped = rect.intersection(screen.frame)
                guard !clipped.isNull, clipped.width >= 24, clipped.height >= 24 else { return nil }
                return (clipped.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY),id)
            }
            result.append(FrozenScreen(
                screen: screen,
                image: image,
                scale: CGFloat(image.width) / max(1, screen.frame.width),
                windows: local
            ))
        }
        guard !result.isEmpty else { throw ScreenCaptureError.failed("没有找到可截图的显示器") }
        return result
    }

    static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Normal app windows, front to back, in global Cocoa coordinates (origin at the bottom left
    /// of the main display).
    private static func visibleWindowRects() -> [(CGRect, CGWindowID)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return info.compactMap { window in
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let cg = CGRect(dictionaryRepresentation: dict),
                  cg.width > 40, cg.height > 40 else { return nil }
            // Core Graphics uses a top-left origin.
            guard let id = window[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return (CGRect(x: cg.minX, y: mainHeight - cg.maxY, width: cg.width, height: cg.height), id)
        }
    }
}

/// Standard screenshots stay in memory. Compressed file copies use one private cache directory.
enum ScreenshotOutput {
    static func defaultFileName(date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "截图 \(f.string(from: date)).png"
    }

    /// PNG tagged with the screen's DPI, so apps that honour it paste at the size it was on screen.
    static func pngData(_ image: CGImage, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        let dpi = 72 * max(1, scale)
        CGImageDestinationAddImage(dest, image, [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    @discardableResult
    static func copy(_ image: CGImage, scale: CGFloat) -> Bool {
        guard let png = pngData(image, scale: scale) else { return false }
        return ImageClipboard.write(png)
    }

    // MARK: - Compressed copies

    /// The one temporary file used when copying a compressed JPEG / PNG (chat apps take a file
    /// more reliably than raw JPEG data). It is overwritten each time and deleted on quit.
    static var compressedCopyURL: URL {
        URL.cachesDirectory.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.local.cathide", isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
    }

    static func copyCompressed(_ result: SmartCompressor.Result, baseName: String) -> Bool {
        let dir = compressedCopyURL
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = (baseName as NSString).lastPathComponent
            let safe = ["", ".", "..", "/"].contains(file) ? "图片" : file
            let url = dir.appendingPathComponent(safe).appendingPathExtension(result.format.fileExtension)
            try result.data.write(to: url, options: .atomic)
            let pb = NSPasteboard.general
            pb.clearContents()
            let fileWritten = pb.writeObjects([url as NSURL])
            let dataWritten = pb.setData(result.data, forType: NSPasteboard.PasteboardType(result.format.utType.identifier))
            return fileWritten || dataWritten
        } catch {
            return false
        }
    }

    static func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: compressedCopyURL)
    }
}
