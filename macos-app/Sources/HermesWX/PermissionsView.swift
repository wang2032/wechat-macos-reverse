import SwiftUI

struct PermissionsView: View {
    @Bindable var pm: ProcessManager
    var embedded: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    if !embedded {
                        PageHeader(
                            title: "权限自检",
                            subtitle: "检查 macOS TCC 系统授权与本地运行依赖（本应用已关闭 App Sandbox）"
                        )
                    } else {
                        SectionHeader(title: "系统权限与环境检查", subtitle: "关闭沙盒运行，TCC 权限归属于 HermesWX.app")
                    }
                    Spacer()
                    Button {
                        Task { await pm.refreshAll(includeLogs: false) }
                    } label: {
                        Label("重新检测", systemImage: "arrow.clockwise")
                    }
                }

                SurfaceCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        SectionHeader(title: "macOS 系统隐私权限")
                        permRow(
                            "微信容器目录读取（完全磁盘访问权限）",
                            desc: "读取 ~/Library/Containers/com.tencent.xinWeChat 下数据库与图片缓存",
                            ok: pm.permissions.wechatContainerReadable,
                            settingsAnchor: "Privacy_AllFiles"
                        )
                        Divider().opacity(0.5)
                        permRow(
                            "辅助功能权限 (Accessibility)",
                            desc: "用于自动化控制与窗口状态交互",
                            ok: pm.permissions.accessibilityTrusted,
                            settingsAnchor: "Privacy_Accessibility"
                        )
                    }
                }

                SurfaceCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        SectionHeader(title: "本地运行依赖")
                        permRow(
                            "官方微信客户端",
                            desc: pm.config.originalWeChatApp,
                            ok: pm.permissions.originalWeChatExists
                        )
                        Divider().opacity(0.5)
                        permRow(
                            "wxagent.dylib 注入库",
                            desc: pm.config.dylibPath,
                            ok: pm.permissions.dylibExists
                        )
                        Divider().opacity(0.5)
                        permRow(
                            "Python 3 运行时",
                            desc: pm.config.pythonBin,
                            ok: pm.permissions.pythonExists
                        )
                    }
                }
            }
            .padding(24)
        }
        .background(AppPalette.canvas)
    }

    private func permRow(_ title: String, desc: String, ok: Bool, settingsAnchor: String? = nil) -> some View {
        HStack(spacing: 12) {
            IconBadge(
                symbol: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                color: ok ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange,
                size: 32,
                iconSize: 15
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppPalette.ink)
                Text(desc)
                    .font(.system(size: 11))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            StatusPill(
                text: ok ? "已就绪" : "待处理",
                color: ok ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange,
                showDot: false
            )
            if !ok, let anchor = settingsAnchor {
                Button("前往设置") {
                    pm.openSystemPrivacySettings(anchor)
                }
                .controlSize(.small)
            }
        }
    }
}
