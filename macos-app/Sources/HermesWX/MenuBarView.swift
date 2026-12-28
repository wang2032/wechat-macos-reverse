import AppKit
import SwiftUI

struct MenuBarView: View {
    @Bindable var pm: ProcessManager
    @Environment(\.openWindow) private var openWindow

    private let gridColumns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(symbol: pm.readiness.symbolName, color: pm.readiness.color, size: 32, iconSize: 15)
                VStack(alignment: .leading, spacing: 1) {
                    Text("HermesWX")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(AppPalette.ink)
                    Text(pm.isBusy ? pm.busyMessage : pm.readiness.label)
                        .font(.system(size: 11))
                        .foregroundStyle(AppPalette.muted)
                        .lineLimit(1)
                }
                Spacer()
                Button("主控制台") {
                    pm.selectedSidebar = .overview
                    openMainConsole()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            LazyVGrid(columns: gridColumns, spacing: 8) {
                miniTile(
                    title: "微信副本",
                    value: wechatMiniValue,
                    icon: "message.fill",
                    ok: pm.health.copyWeChatRunning && pm.health.agentAlive
                )
                miniTile(
                    title: "SendAPI :\(pm.config.sendapiPort)",
                    value: pm.health.sendapiReachable ? "seq \(pm.health.seq)" : "未启动",
                    icon: "network",
                    ok: pm.health.sendapiReachable && pm.health.hooked
                )
                miniTile(
                    title: "Hermes :\(pm.config.hermesPort)",
                    value: pm.health.hermesReachable ? "推送 \(pm.health.webhookSent)" : "未启动",
                    icon: "sparkles",
                    ok: pm.health.hermesReachable && pm.health.webhookBound
                )
                miniTile(
                    title: "媒体密钥",
                    value: pm.health.hasAesKey ? "AES 就绪" : "待获取",
                    icon: "key.fill",
                    ok: pm.health.hasAesKey
                )
            }

            if pm.health.versionMismatch {
                quickFixBanner(text: "官方微信已升级，需重签副本", button: "去更新") {
                    pm.diagnosticsTab = .copy
                    pm.selectedSidebar = .diagnostics
                    openMainConsole()
                }
            } else if pm.health.dylibNewerThanWeChatProcess {
                quickFixBanner(text: "发现新版 dylib，重启后生效", button: "重启") {
                    Task { await pm.startOrRestartAll() }
                }
            } else if pm.health.agentAlive && !pm.health.hasAesKey {
                quickFixBanner(text: "尚未拿到图片解密 AES 密钥", button: "刷新密钥") {
                    Task { await pm.refreshMediaKeys() }
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { await pm.startOrRestartAll() }
                } label: {
                    Label(pm.health.copyWeChatRunning ? "重启全部" : "一键启动", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(pm.isBusy)

                Button {
                    pm.bringWeChatToFront()
                } label: {
                    Label("前置微信", systemImage: "macwindow")
                }
                .disabled(!pm.health.copyWeChatRunning)

                Button {
                    Task { await pm.stopAllServices() }
                } label: {
                    Image(systemName: "stop.fill")
                }
                .help("停止全部服务")
                .disabled(pm.isBusy)
            }
            .controlSize(.small)

            if !pm.pendingDrafts.isEmpty || !pm.pendingApprovals.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("待办审批 (\(pm.pendingCount))")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppPalette.muted)
                        Spacer()
                        Button("全部查看") {
                            pm.selectedSidebar = .inbox
                            openMainConsole()
                        }
                        .font(.system(size: 10))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }

                    ForEach(pm.pendingDrafts.prefix(2)) { draft in
                        SurfaceCard(padding: 8, cornerRadius: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(draft.displayTitle)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(AppPalette.ink)
                                        .lineLimit(1)
                                    Spacer()
                                    Button("发送") { Task { await pm.approveDraft(draft.id) } }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.mini)
                                    Button("驳回") { Task { await pm.rejectDraft(draft.id) } }
                                        .controlSize(.mini)
                                }
                                if let reply = draft.replyText, !reply.isEmpty {
                                    Text(reply)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(AppPalette.muted)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }

                    ForEach(pm.pendingApprovals.prefix(2)) { app in
                        SurfaceCard(padding: 8, cornerRadius: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("工具 · \(app.toolName)")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(AppPalette.ink)
                                    if let reason = app.reason, !reason.isEmpty {
                                        Text(reason)
                                            .font(.system(size: 10))
                                            .foregroundStyle(AppPalette.muted)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("批准") { Task { await pm.approveTool(app.id) } }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                Button("拒绝") { Task { await pm.rejectTool(app.id) } }
                                    .controlSize(.mini)
                            }
                        }
                    }
                }
            }

            Divider().opacity(0.5)

            HStack(spacing: 12) {
                Button {
                    pm.diagnosticsTab = .logs
                    pm.selectedSidebar = .diagnostics
                    openMainConsole()
                } label: {
                    Label("日志", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(AppPalette.muted)

                Button {
                    pm.selectedSidebar = .settings
                    openMainConsole()
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(AppPalette.muted)

                Spacer()

                Button("退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 356)
        .background(AppPalette.canvas)
    }

    private var wechatMiniValue: String {
        if pm.health.originalWeChatRunning { return "原版冲突" }
        if !pm.health.copyWeChatRunning { return "未启动" }
        if !pm.health.agentAlive { return "未注入" }
        if !pm.health.selfWxid.isEmpty { return "已登录" }
        return "待扫码"
    }

    private func miniTile(title: String, value: String, icon: String, ok: Bool) -> some View {
        let color = ok ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 24, height: 24)
                .background(color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                Text(value)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AppPalette.ink)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(AppPalette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AppPalette.border, lineWidth: 1)
        )
    }

    private func quickFixBanner(text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(AppPalette.ink)
                .lineLimit(1)
            Spacer()
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(pm.isBusy)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func openMainConsole() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }
}
