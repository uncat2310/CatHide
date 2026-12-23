import Combine
import AppKit
import KeyboardShortcuts
import SwiftUI

/// First-launch permission and shortcut settings.
/// Reopen it from 猫猫藏藏 → 欢迎与权限….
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
                Text("欢迎使用猫猫藏藏")
                    .font(.title2.weight(.semibold))
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    permissionRow
                    Divider().padding(.vertical, 8)
                    HStack {
                        Text("截图与录屏快捷键")
                        Spacer()
                        KeyboardShortcuts.Recorder(for: .screenshot)
                    }
                    Divider().padding(.vertical, 8)
                    Toggle("关闭窗口后保留在菜单栏", isOn: $resident)
                    Divider().padding(.vertical, 8)
                    Toggle(isOn: Binding(
                        get: { launchAtLogin },
                        set: { on in
                            loginError = ResidentMode.setLaunchesAtLogin(on)
                            launchAtLogin = ResidentMode.launchesAtLogin
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("登录时自动启动")
                            if let loginError {
                                Text(loginError)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .padding(6)
            }

            HStack {
                Spacer()
                Button(welcomeDone ? "完成" : "开始使用") {
                    welcomeDone = true
                    dismissWindow(id: Self.windowID)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .padding(.top, 8)
        .frame(width: 520)
        .onReceive(poll) { _ in
            hasPermission = ScreenCapture.hasPermission
            launchAtLogin = ResidentMode.launchesAtLogin
        }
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
                if !hasPermission {
                    Text(askedForPermission ? "允许猫猫藏藏录制屏幕后，重新打开应用。" : "截图和录屏需要此权限。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if hasPermission {
                Text("已允许")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            } else if askedForPermission {
                VStack(alignment: .trailing, spacing: 6) {
                    Button("打开系统设置") { ScreenCapture.openPermissionSettings() }
                    Button("重新打开应用") { Self.relaunch() }
                }
            } else {
                Button("允许…") {
                    askedForPermission = true
                    ScreenCapture.requestPermission()
                    ScreenCapture.openPermissionSettings()
                }
                .buttonStyle(.borderedProminent)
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
