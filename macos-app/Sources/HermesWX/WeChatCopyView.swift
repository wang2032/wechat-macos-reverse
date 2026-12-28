import SwiftUI

struct WeChatCopyView: View {
    @Bindable var pm: ProcessManager
    var embedded: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    if !embedded {
                        PageHeader(
                            title: "副本与重签",
                            subtitle: "比对官方微信与注入副本版本，并在升级前通过 wxprobe 静态校验"
                        )
                    } else {
                        SectionHeader(title: "微信副本与重签向导", subtitle: "比对版本并在升级前运行 wxprobe")
                    }
                    Spacer()
                    Button("运行 wxprobe 自检") {
                        Task { await pm.runWxProbeCheck() }
                    }
                    .disabled(pm.isBusy)

                    Button("安装 / 更新并重签副本") {
                        Task { await pm.installOrUpgradeCopy() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pm.isBusy)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                    versionCard(
                        title: "官方原版 WeChat.app",
                        value: pm.health.origVersion.display,
                        path: pm.config.originalWeChatApp,
                        ok: pm.health.origVersion.exists
                    )
                    versionCard(
                        title: "注入副本 WeChat-wxr.app",
                        value: pm.health.copyVersion.display,
                        path: pm.config.copyWeChatApp,
                        ok: pm.health.copyVersion.exists && !pm.health.versionMismatch
                    )
                    versionCard(
                        title: "wxagent.dylib 编译时间",
                        value: formatDylibDate(pm.health.dylibModDate),
                        path: pm.config.dylibPath,
                        ok: pm.permissions.dylibExists && !pm.health.dylibNewerThanWeChatProcess
                    )
                }

                if pm.health.versionMismatch {
                    SurfaceCard(padding: 14) {
                        HStack(spacing: 10) {
                            IconBadge(symbol: "exclamationmark.triangle.fill", color: .orange, size: 30, iconSize: 14)
                            Text("检测到官方微信与注入副本版本不一致。点击右上角“安装 / 更新并重签副本”会自动复制并签名（重签后需重新扫码一次）。")
                                .font(.system(size: 12))
                                .foregroundStyle(AppPalette.ink)
                        }
                    }
                }

                SurfaceCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionHeader(title: "wxprobe 静态槽位校验", subtitle: pm.health.probeStatusText)
                        if pm.health.probeDetails.isEmpty {
                            Text("点击右上角“运行 wxprobe 自检”可验证官方微信 wechat.dylib 的发送槽位与 Newsync Hook 定位是否正常。")
                                .font(.system(size: 12))
                                .foregroundStyle(AppPalette.muted)
                        } else {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(pm.health.probeDetails, id: \.self) { line in
                                    Text(line)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(line.contains("[ OK ]") ? Color(red: 0.09, green: 0.64, blue: 0.29) : .red)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(AppPalette.canvas)
    }

    private func versionCard(title: String, value: String, path: String, ok: Bool) -> some View {
        SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(ok ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange).frame(width: 7, height: 7)
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AppPalette.muted)
                }
                Text(value)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(AppPalette.ink)
                Text(path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func formatDylibDate(_ d: Date?) -> String {
        guard let d else { return "不存在" }
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        return df.string(from: d)
    }
}
