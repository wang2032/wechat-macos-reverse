import SwiftUI

struct OverviewView: View {
    @Bindable var pm: ProcessManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(
                    title: "运行总览",
                    subtitle: "按依赖顺序追踪「微信副本 → 注入通道 → 协议网关 → 智能中枢」全链路状态"
                )

                // Top Control Strip
                SurfaceCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(pm.readiness.color.opacity(0.12))
                                .frame(width: 50, height: 50)
                            Image(systemName: pm.readiness.symbolName)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(pm.readiness.color)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 10) {
                                Text(pm.readiness.label)
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(AppPalette.ink)
                                if !pm.health.selfWxid.isEmpty {
                                    StatusPill(text: pm.health.selfWxid, color: .accentColor, showDot: false)
                                }
                            }
                            Text(diagnosisSummary)
                                .font(.system(size: 12))
                                .foregroundStyle(AppPalette.muted)
                        }

                        Spacer()

                        HStack(spacing: 10) {
                            Button {
                                Task { await pm.startOrRestartAll() }
                            } label: {
                                Label(pm.health.copyWeChatRunning ? "重启全链路" : "一键启动", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(pm.isBusy)

                            Button {
                                pm.bringWeChatToFront()
                            } label: {
                                Label("前置微信", systemImage: "macwindow")
                            }
                            .controlSize(.large)
                            .disabled(!pm.health.copyWeChatRunning)

                            Button {
                                Task { await pm.stopAllServices() }
                            } label: {
                                Image(systemName: "stop.fill")
                            }
                            .controlSize(.large)
                            .help("停止全部服务")
                            .disabled(pm.isBusy)
                        }
                    }
                }

                // 4-Step Causal Pipeline
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "端到端运行链路", subtitle: "任一环节异常时，下游会自动断开")

                    SurfaceCard(padding: 18) {
                        HStack(spacing: 8) {
                            pipelineNode(
                                step: "1",
                                title: "微信副本",
                                detail: step1Detail,
                                state: step1State,
                                actionLabel: pm.health.versionMismatch ? "更新重签" : (pm.health.copyWeChatRunning ? "前置" : nil),
                                action: {
                                    if pm.health.versionMismatch {
                                        pm.diagnosticsTab = .copy
                                        pm.selectedSidebar = .diagnostics
                                    } else {
                                        pm.bringWeChatToFront()
                                    }
                                }
                            )

                            pipelineArrow(active: step1State == .ok)

                            pipelineNode(
                                step: "2",
                                title: "wxagent 注入",
                                detail: step2Detail,
                                state: step2State,
                                actionLabel: pm.health.dylibNewerThanWeChatProcess ? "重载 dylib" : nil,
                                action: { Task { await pm.startOrRestartAll() } }
                            )

                            pipelineArrow(active: step2State == .ok)

                            pipelineNode(
                                step: "3",
                                title: "SendAPI :\(pm.config.sendapiPort)",
                                detail: step3Detail,
                                state: step3State,
                                actionLabel: !pm.health.hasAesKey && pm.health.agentAlive ? "刷新密钥" : nil,
                                action: { Task { await pm.refreshMediaKeys() } }
                            )

                            pipelineArrow(active: step3State == .ok)

                            pipelineNode(
                                step: "4",
                                title: "Hermes :\(pm.config.hermesPort)",
                                detail: step4Detail,
                                state: step4State,
                                actionLabel: pm.health.hermesReachable && !pm.health.webhookBound ? "绑定通道" : nil,
                                action: { Task { await pm.bindHermesWebhook() } }
                            )
                        }
                    }
                }

                // Quick Business Entry Cards
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "业务入口", subtitle: "点击卡片直接进入对应工作区")
                    HStack(spacing: 14) {
                        quickJumpCard(
                            title: "待办审批",
                            value: "\(pm.pendingCount)",
                            unit: "条待确认",
                            icon: "tray.full.fill",
                            color: pm.pendingCount > 0 ? .orange : Color(red: 0.09, green: 0.64, blue: 0.29)
                        ) {
                            pm.selectedSidebar = .inbox
                        }

                        quickJumpCard(
                            title: "消息归档",
                            value: "\(pm.health.totalEventsCount)",
                            unit: "条 · 推送成功 \(pm.health.webhookSent)",
                            icon: "bubble.left.and.bubble.right.fill",
                            color: Color(red: 0.15, green: 0.39, blue: 0.92)
                        ) {
                            pm.selectedSidebar = .messages
                        }

                        quickJumpCard(
                            title: "本地知识库",
                            value: "\(pm.health.totalKBDocsCount)",
                            unit: "篇文档 · 策略 \(pm.policies.count) 条",
                            icon: "books.vertical.fill",
                            color: .purple
                        ) {
                            pm.selectedSidebar = .knowledge
                        }

                        quickJumpCard(
                            title: "图片 AES 密钥",
                            value: pm.health.hasAesKey ? "就绪" : "待采集",
                            unit: pm.health.hasXorKey ? "XOR 已就绪" : "等待登录",
                            icon: "key.fill",
                            color: pm.health.hasAesKey ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange
                        ) {
                            Task { await pm.refreshMediaKeys() }
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(AppPalette.canvas)
    }

    private enum NodeState { case ok, warn, err }

    private var step1State: NodeState {
        if pm.health.originalWeChatRunning || !pm.health.copyVersion.exists { return .err }
        if pm.health.versionMismatch || !pm.health.copyWeChatRunning { return .warn }
        return .ok
    }

    private var step2State: NodeState {
        if !pm.health.copyWeChatRunning || !pm.health.agentAlive { return .err }
        if !pm.health.copyWeChatInjected || pm.health.dylibNewerThanWeChatProcess { return .warn }
        return .ok
    }

    private var step3State: NodeState {
        if !pm.health.sendapiReachable { return .err }
        if !pm.health.hooked { return .warn }
        return .ok
    }

    private var step4State: NodeState {
        if !pm.health.hermesReachable { return .err }
        if !pm.health.webhookBound { return .warn }
        return .ok
    }

    private var step1Detail: String {
        if pm.health.originalWeChatRunning { return "原版微信冲突" }
        if !pm.health.copyVersion.exists { return "未安装副本" }
        if pm.health.versionMismatch { return "版本落后原版" }
        if let pid = pm.health.copyWeChatPid { return "PID \(pid) · v\(pm.health.copyVersion.shortVersion)" }
        return "未启动"
    }

    private var step2Detail: String {
        if !pm.health.copyWeChatRunning { return "等待第 1 步" }
        if !pm.health.copyWeChatInjected { return "未带参数注入" }
        if !pm.health.agentAlive { return "socket 未通" }
        if pm.health.dylibNewerThanWeChatProcess { return "有新版 dylib" }
        return "Socket 已通"
    }

    private var step3Detail: String {
        if !pm.health.sendapiReachable { return "端口未监听" }
        if !pm.health.hooked { return "等待登录挂载" }
        return "newsync · seq \(pm.health.seq)"
    }

    private var step4Detail: String {
        if !pm.health.hermesReachable { return "端口未监听" }
        if !pm.health.webhookBound { return "Webhook 未绑" }
        return "在线 · 失败 \(pm.health.webhookFailed)"
    }

    private var diagnosisSummary: String {
        if pm.isBusy { return pm.busyMessage.isEmpty ? "正在执行..." : pm.busyMessage }
        if step1State != .ok { return "第 1 步异常：\(step1Detail)。" }
        if step2State != .ok { return "第 2 步未就绪：\(step2Detail)。建议点击右侧「重启全链路」。" }
        if step3State != .ok { return "第 3 步等待就绪：\(step3Detail)。" }
        if step4State != .ok { return "第 4 步未接通：\(step4Detail)。" }
        if !pm.health.hasAesKey { return "链路已通，但尚未拿到图片解密 AES 密钥。" }
        return "四步链路全部打通，可正常收发消息、生成拟稿与解密图片。"
    }

    private func pipelineNode(
        step: String,
        title: String,
        detail: String,
        state: NodeState,
        actionLabel: String?,
        action: @escaping () -> Void
    ) -> some View {
        let color: Color = {
            switch state {
            case .ok: return Color(red: 0.09, green: 0.64, blue: 0.29)
            case .warn: return Color(red: 0.85, green: 0.47, blue: 0.02)
            case .err: return Color(red: 0.86, green: 0.15, blue: 0.15)
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(step)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(color)
                    .clipShape(Circle())
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(AppPalette.ink)
                    .lineLimit(1)
                Spacer()
            }
            Text(detail)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
            if let actionLabel {
                Button(actionLabel, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Text(" ")
                    .font(.system(size: 11))
                    .frame(height: 18)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(color.opacity(0.25), lineWidth: 1)
        )
    }

    private func pipelineArrow(active: Bool) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(active ? Color(red: 0.09, green: 0.64, blue: 0.29) : AppPalette.muted.opacity(0.4))
    }

    private func quickJumpCard(
        title: String,
        value: String,
        unit: String,
        icon: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            SurfaceCard(padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        IconBadge(symbol: icon, color: color, size: 30, iconSize: 13)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppPalette.muted)
                    }
                    Text(value)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(AppPalette.ink)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(AppPalette.ink)
                        Text(unit)
                            .font(.system(size: 11))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }
}
