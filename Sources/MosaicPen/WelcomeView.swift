import AppKit
import KeyboardShortcuts
import SwiftUI

/// First-launch window: what the app does, the one permission it needs (with a button that
/// opens the right page in System Settings), and the three settings people usually want.
/// Reopen it from 猫猫藏藏 → 欢迎与权限设置….
struct WelcomeView: View {
    static let windowID = "welcome"
    static let doneKey = "catHide.welcomeDone"

    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage(ResidentMode.key) private var resident = true
    @AppStorage(WelcomeView.doneKey) private var welcomeDone = false
    @State private var hasPermission = ScreenCapture.hasPermission
    @State private var askedForPermission = false
    @State private var launchAtLogin = ResidentMode.launchesAtLogin
    @State private var loginError: String?

    /// System Settings does not tell us when the switch is flipped, so look again every second
    /// while this window is open.
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用猫猫藏藏")
                        .font(.title2.weight(.semibold))
                    Text("截图、标注、打码、压缩，全部在本机完成，不上传。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                feature("camera.viewfinder", "按 \(shortcutText) 截图", "拖选区域或点选窗口，直接画笔、箭头、马赛克标注，回车复制去聊天里粘贴。")
                feature("eye.slash", "打码与自动识别", "拖入图片或 PDF，一键找出手机号、证件号、地址、二维码等并打码。")
                feature("arrow.down.right.and.arrow.up.left", "智能压缩", "自动选格式和质量，发图更小、看起来不变。")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    permissionRow
                    Divider().padding(.vertical, 8)
                    HStack {
                        Text("截图快捷键")
                        Spacer()
                        KeyboardShortcuts.Recorder(for: .screenshot)
                    }
                    Divider().padding(.vertical, 8)
                    Toggle("关闭窗口后常驻菜单栏（推荐）", isOn: $resident)
                    Divider().padding(.vertical, 8)
                    Toggle(isOn: Binding(
                        get: { launchAtLogin },
                        set: { on in
                            loginError = ResidentMode.setLaunchesAtLogin(on)
                            launchAtLogin = ResidentMode.launchesAtLogin
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开机自动启动")
                            if let loginError {
                                Text("设置失败：\(loginError)")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .padding(6)
            }

            HStack {
                Text("之后可在「猫猫藏藏 → 设置…」里修改，或从菜单栏图标进入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("开始使用") {
                    welcomeDone = true
                    dismissWindow(id: Self.windowID)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onReceive(poll) { _ in
            hasPermission = ScreenCapture.hasPermission
            launchAtLogin = ResidentMode.launchesAtLogin
        }
    }

    private var shortcutText: String {
        KeyboardShortcuts.getShortcut(for: .screenshot)?.description ?? "快捷键"
    }

    @ViewBuilder
    private var permissionRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: hasPermission ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(hasPermission ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("屏幕录制权限")
                    .font(.body.weight(.medium))
                Text(permissionHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if hasPermission {
                Text("已开启")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            } else if askedForPermission {
                VStack(alignment: .trailing, spacing: 6) {
                    Button("打开系统设置") { ScreenCapture.openPermissionSettings() }
                    Button("重新打开猫猫藏藏") { Self.relaunch() }
                }
            } else {
                Button("去开启") {
                    askedForPermission = true
                    ScreenCapture.requestPermission()
                    ScreenCapture.openPermissionSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var permissionHint: String {
        if hasPermission {
            return "截图功能可以正常使用。"
        }
        if askedForPermission {
            return "在「隐私与安全性 → 屏幕与系统录音」里打开「猫猫藏藏」，然后点「重新打开猫猫藏藏」生效。"
        }
        return "截图需要它；只用于读取你框选的屏幕画面，不录屏、不上传。打码图片不需要这个权限。"
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 24)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// macOS applies a new Screen Recording permission only to a fresh process.
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
