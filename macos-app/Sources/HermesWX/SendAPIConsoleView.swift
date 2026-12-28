import AppKit
import SwiftUI

private struct EndpointGroup: Identifiable {
    let id: String
    let title: String
    let items: [EndpointSpec]
}

private struct EndpointSpec: Identifiable, Hashable {
    let id: String
    let method: String
    let path: String
    let title: String
    let desc: String
    let sampleBody: String
}

private let endpointGroups: [EndpointGroup] = [
    EndpointGroup(id: "engine", title: "引擎与探活", items: [
        EndpointSpec(id: "health", method: "GET", path: "/health", title: "引擎探活", desc: "检查 wxagent.sock 与微信主进程状态", sampleBody: ""),
        EndpointSpec(id: "status", method: "GET", path: "/api/status", title: "Agent 运行态", desc: "获取 Qt 槽位地址、窗口数与注入详情", sampleBody: ""),
        EndpointSpec(id: "resolve", method: "GET", path: "/api/resolve", title: "符号定位自检", desc: "重新触发运行时内存符号定位", sampleBody: ""),
        EndpointSpec(id: "log", method: "GET", path: "/api/log", title: "Agent 内存日志", desc: "读取 wxagent 最近内部调用记录", sampleBody: ""),
    ]),
    EndpointGroup(id: "sync", title: "实时总线 & Webhook", items: [
        EndpointSpec(id: "sync_status", method: "GET", path: "/api/sync/status", title: "同步总线状态", desc: "查看 newsync 拦截开关、当前 seq 与 self_wxid", sampleBody: ""),
        EndpointSpec(id: "sync_on", method: "POST", path: "/api/sync/hook", title: "开启 newsync", desc: "启用微信实时收消息 Hook", sampleBody: "{\n  \"enable\": true\n}"),
        EndpointSpec(id: "sync_recent", method: "GET", path: "/api/sync/recent?limit=10", title: "拉取最近事件", desc: "非阻塞获取内存环形缓冲区最新消息", sampleBody: ""),
        EndpointSpec(id: "wh_get", method: "GET", path: "/api/webhook", title: "Webhook 状态", desc: "查看已绑定 URL 与推送成功/失败统计", sampleBody: ""),
        EndpointSpec(id: "wh_test", method: "POST", path: "/api/webhook/test", title: "测试 Webhook", desc: "向已绑定的下游发送一条测试事件", sampleBody: "{}"),
    ]),
    EndpointGroup(id: "contacts", title: "好友与群管理", items: [
        EndpointSpec(id: "friends", method: "GET", path: "/api/friends?limit=20", title: "好友/群列表", desc: "通过 CGI 实时拉取在线联系人与群聊", sampleBody: ""),
        EndpointSpec(id: "search_contact", method: "POST", path: "/api/contact/search", title: "搜索陌生人", desc: "按微信号或手机号精确检索", sampleBody: "{\n  \"query\": \"wxid_...\"\n}"),
        EndpointSpec(id: "group_detail", method: "POST", path: "/api/group/detail", title: "群详情与公告", desc: "获取群成员与群公告信息", sampleBody: "{\n  \"chat\": \"123456@chatroom\"\n}"),
    ]),
    EndpointGroup(id: "media", title: "媒体解密", items: [
        EndpointSpec(id: "media_keys", method: "GET", path: "/api/media/keys?refresh=1", title: "获取/刷新 .dat 密钥", desc: "从微信进程内存提取 XOR 与 AES-ECB 密钥", sampleBody: ""),
        EndpointSpec(id: "media_lookup", method: "GET", path: "/api/media/lookup?md5=", title: "按 MD5 定位媒体", desc: "通过 hardlink.db 定位图片/视频文件路径", sampleBody: ""),
    ]),
    EndpointGroup(id: "sns", title: "朋友圈 & RawCGI", items: [
        EndpointSpec(id: "sns_timeline", method: "GET", path: "/api/sns/timeline?limit=10", title: "朋友圈主页流", desc: "拉取最近朋友圈动态", sampleBody: ""),
        EndpointSpec(id: "rawcgi", method: "POST", path: "/api/rawcgi", title: "RawCGI 透传", desc: "直接向任意 cmdid 下发 Protobuf Hex", sampleBody: "{\n  \"cmdid\": 138,\n  \"hex\": \"\"\n}"),
    ]),
]

struct SendAPIConsoleView: View {
    @Bindable var pm: ProcessManager
    @State private var modeTab = 0 // 0 接口工作台, 1 完整 Web 目录

    @State private var selectedSpecId = "health"
    @State private var httpMethod = "GET"
    @State private var apiPath = "/health"
    @State private var requestBody = ""
    @State private var responseText = "在左侧选择一个接口，点击「发送请求」查看结果"
    @State private var responseCode = 0
    @State private var responseMs = 0
    @State private var isCalling = false

    private var selectedSpec: EndpointSpec? {
        for g in endpointGroups {
            if let hit = g.items.first(where: { $0.id == selectedSpecId }) { return hit }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(
                    title: "协议调试",
                    subtitle: "SendAPI 127.0.0.1:\(pm.config.sendapiPort) · \(pm.health.sendapiReachable ? "在线 (seq \(pm.health.seq))" : "未运行")"
                )
                Spacer()
                Picker("", selection: $modeTab) {
                    Text("接口工作台").tag(0)
                    Text("完整 Web 目录").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            if !pm.health.sendapiReachable && modeTab == 0 {
                offlineNotice
            } else if modeTab == 1 {
                fullWebView
            } else {
                HSplitView {
                    catalogSidebar
                        .frame(minWidth: 220, idealWidth: 245, maxWidth: 280)
                    requestResponsePane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(AppPalette.canvas)
    }

    // MARK: - Left Categorized Catalog

    private var catalogSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(endpointGroups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppPalette.muted)
                            .padding(.horizontal, 6)

                        ForEach(group.items) { spec in
                            let isSel = selectedSpecId == spec.id
                            Button {
                                selectedSpecId = spec.id
                                httpMethod = spec.method
                                apiPath = spec.path
                                requestBody = spec.sampleBody
                            } label: {
                                HStack(spacing: 8) {
                                    Text(spec.method)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(methodColor(spec.method))
                                        .frame(width: 34, alignment: .leading)
                                    Text(spec.title)
                                        .font(.system(size: 12, weight: isSel ? .semibold : .regular))
                                        .foregroundStyle(AppPalette.ink)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isSel ? Color.accentColor.opacity(0.11) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(14)
        }
        .background(AppPalette.card)
    }

    // MARK: - Right Request & Response Pane

    private var requestResponsePane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SurfaceCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        if let spec = selectedSpec {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(spec.title)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(AppPalette.ink)
                                Text(spec.desc)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(AppPalette.muted)
                            }
                        }

                        HStack(spacing: 10) {
                            Picker("", selection: $httpMethod) {
                                Text("GET").tag("GET")
                                Text("POST").tag("POST")
                                Text("DELETE").tag("DELETE")
                            }
                            .frame(width: 96)

                            TextField("/health", text: $apiPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))

                            Button {
                                Task { await executeRequest() }
                            } label: {
                                Label(isCalling ? "请求中..." : "发送请求", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isCalling || apiPath.trimmingCharacters(in: .whitespaces).isEmpty)
                        }

                        if httpMethod == "POST" {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("JSON 请求体")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(AppPalette.muted)
                                TextEditor(text: $requestBody)
                                    .font(.system(size: 12, design: .monospaced))
                                    .scrollContentBackground(.hidden)
                                    .padding(8)
                                    .frame(height: 105)
                                    .background(AppPalette.subtleFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(AppPalette.border, lineWidth: 1)
                                    )
                            }
                        }
                    }
                }

                SurfaceCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            SectionHeader(title: "响应结果")
                            if responseCode > 0 {
                                StatusPill(
                                    text: "HTTP \(responseCode) · \(responseMs)ms",
                                    color: responseCode < 400 ? Color(red: 0.09, green: 0.64, blue: 0.29) : .red,
                                    showDot: false
                                )
                            }
                            Button("复制") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(responseText, forType: .string)
                                pm.actionBanner = "已复制响应 JSON"
                            }
                            .controlSize(.small)
                        }

                        ScrollView {
                            Text(responseText)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(AppPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .frame(minHeight: 260)
                        .background(AppPalette.subtleFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .padding(20)
        }
        .background(AppPalette.canvas)
    }

    @ViewBuilder
    private var fullWebView: some View {
        if pm.health.sendapiReachable, let url = URL(string: pm.config.sendapiBaseURL) {
            WebViewContainer(
                url: url,
                reloadToken: pm.webReloadToken,
                hermesTab: nil,
                hideWebTopbar: true
            )
        } else {
            offlineNotice
        }
    }

    private var offlineNotice: some View {
        VStack(spacing: 12) {
            IconBadge(symbol: "network.slash", color: AppPalette.muted, size: 48, iconSize: 22)
            Text("SendAPI (:\(pm.config.sendapiPort)) 尚未启动")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppPalette.ink)
            Button("一键启动全部服务") {
                Task { await pm.startOrRestartAll() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(pm.isBusy)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func methodColor(_ m: String) -> Color {
        switch m {
        case "POST": return Color(red: 0.15, green: 0.39, blue: 0.92)
        case "DELETE": return .red
        default: return Color(red: 0.09, green: 0.64, blue: 0.29)
        }
    }

    private func executeRequest() async {
        isCalling = true
        defer { isCalling = false }
        let res = await pm.callSendapi(
            method: httpMethod,
            path: apiPath.trimmingCharacters(in: .whitespacesAndNewlines),
            jsonBody: httpMethod == "POST" ? requestBody : nil
        )
        responseCode = res.status
        responseMs = res.elapsedMs
        responseText = res.body
    }
}
