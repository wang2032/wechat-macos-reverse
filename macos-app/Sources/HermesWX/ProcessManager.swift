import AppKit
import ApplicationServices
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class ProcessManager {
    static let shared = ProcessManager()

    var config: AppConfig = AppConfig.load()
    var health: ServiceHealth = ServiceHealth()
    var permissions: PermissionStatus = PermissionStatus()
    var pendingDrafts: [PendingDraft] = []
    var pendingApprovals: [PendingApproval] = []
    var recentEvents: [RecentMessageEvent] = []
    var policies: [ChatPolicy] = []
    var friends: [FriendContact] = []
    var kbDocs: [KBDocument] = []
    var kbHits: [KBHit] = []
    var diagnosticsTab: DiagnosticsSubTab = .copy
    var isBusy: Bool = false
    var busyMessage: String = ""
    var actionBanner: String = ""
    var selectedSidebar: SidebarItem? = .overview
    var webReloadToken: UUID = UUID()

    var wechatLogTail: String = ""
    var sendapiLogTail: String = ""
    var hermesLogTail: String = ""

    private var pollTask: Task<Void, Never>?
    private var notifiedDraftIDs: Set<Int> = []
    private var notifiedApprovalIDs: Set<Int> = []
    private var hasSeededNotifications = false
    private var autoKeyRefreshAttempted = false

    private var spawnedPids: [Int32] = []
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.8
        cfg.timeoutIntervalForResource = 2.5
        return URLSession(configuration: cfg)
    }()

    var readiness: OverallReadiness {
        health.computeReadiness(isBusy: isBusy)
    }

    var pendingCount: Int {
        max(pendingDrafts.count + pendingApprovals.count,
            health.totalPendingDraftsCount + health.totalPendingApprovalsCount)
    }

    private init() {
        NotificationManager.shared.onApproveDraft = { [weak self] id in
            Task { await self?.approveDraft(id) }
        }
        NotificationManager.shared.onRejectDraft = { [weak self] id in
            Task { await self?.rejectDraft(id) }
        }
        NotificationManager.shared.onApproveTool = { [weak self] id in
            Task { await self?.approveTool(id) }
        }
        NotificationManager.shared.onRejectTool = { [weak self] id in
            Task { await self?.rejectTool(id) }
        }
        NotificationManager.shared.configure()
    }

    func startMonitoring() {
        guard pollTask == nil else { return }
        pollTask = Task {
            await refreshAll(includeLogs: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                let needLogs = (selectedSidebar == .diagnostics)
                await refreshAll(includeLogs: needLogs)
            }
        }
    }

    func saveConfig(_ newCfg: AppConfig) {
        config = newCfg
        config.save()
        Task { await refreshAll(includeLogs: true) }
    }

    // MARK: - Refresh & Health Probes

    func refreshAll(includeLogs: Bool = false) async {
        let cfg = self.config
        async let procCheck = Task.detached { Self.inspectProcesses(cfg: cfg) }.value
        async let verCheck = Task.detached { Self.inspectVersionsAndDylib(cfg: cfg) }.value
        async let permCheck = Task.detached { Self.inspectPermissions(cfg: cfg) }.value
        async let sendHealth = fetchSendapiHealth(cfg: cfg)
        async let hermesData = fetchHermesData(cfg: cfg)

        let p = await procCheck
        let v = await verCheck
        let perm = await permCheck
        let s = await sendHealth
        let h = await hermesData

        var next = ServiceHealth()
        next.originalWeChatRunning = p.originalRunning
        next.copyWeChatRunning = p.copyRunning
        next.copyWeChatInjected = p.copyInjected
        next.copyWeChatPid = p.copyPid
        next.copyWeChatStartDate = p.copyStartDate

        next.origVersion = v.orig
        next.copyVersion = v.copy
        next.dylibModDate = v.dylibDate
        next.probeStatusText = self.health.probeStatusText
        next.probeDetails = self.health.probeDetails

        next.sendapiReachable = s.reachable
        next.agentAlive = s.agentAlive
        next.hooked = s.hooked
        next.selfWxid = s.selfWxid
        next.seq = s.seq
        next.hasAesKey = s.hasAesKey
        next.hasXorKey = s.hasXorKey
        next.lastAgentError = s.lastError

        next.hermesReachable = h.reachable
        next.webhookBound = s.webhookBound
        next.webhookSent = s.webhookSent
        next.webhookFailed = s.webhookFailed
        next.totalEventsCount = h.totalEventsCount
        next.totalKBDocsCount = h.totalKBDocsCount
        next.totalPendingDraftsCount = h.totalPendingDraftsCount
        next.totalPendingApprovalsCount = h.totalPendingApprovalsCount

        self.health = next
        self.permissions = perm
        self.pendingDrafts = h.drafts
        self.pendingApprovals = h.approvals
        self.recentEvents = h.events
        self.policies = h.policies

        if includeLogs {
            let logs = await Task.detached {
                (
                    Self.tailFile("/tmp/wechat-wxr.log"),
                    Self.tailFile("/tmp/wxr-sendapi.log"),
                    Self.tailFile("/tmp/hermes-wx.log")
                )
            }.value
            self.wechatLogTail = logs.0
            self.sendapiLogTail = logs.1
            self.hermesLogTail = logs.2
        }

        if cfg.autoRefreshKeysOnLogin,
           next.agentAlive,
           (next.hooked || !next.selfWxid.isEmpty),
           !next.hasAesKey,
           !autoKeyRefreshAttempted {
            autoKeyRefreshAttempted = true
            await refreshMediaKeys(silent: true)
        }
        if !next.agentAlive {
            autoKeyRefreshAttempted = false
        }

        handleNotifications(drafts: h.drafts, approvals: h.approvals)
    }

    private func handleNotifications(drafts: [PendingDraft], approvals: [PendingApproval]) {
        if !hasSeededNotifications {
            notifiedDraftIDs = Set(drafts.map(\.id))
            notifiedApprovalIDs = Set(approvals.map(\.id))
            hasSeededNotifications = true
            return
        }
        guard config.enableNotifications else { return }

        for d in drafts where !notifiedDraftIDs.contains(d.id) {
            notifiedDraftIDs.insert(d.id)
            NotificationManager.shared.notifyDraft(d)
        }
        for a in approvals where !notifiedApprovalIDs.contains(a.id) {
            notifiedApprovalIDs.insert(a.id)
            NotificationManager.shared.notifyApproval(a)
        }
    }

    // MARK: - Lifecycle Actions

    func startOrRestartAll() async {
        guard !isBusy else { return }
        isBusy = true
        actionBanner = ""
        defer { isBusy = false }

        let cfg = self.config
        if !FileManager.default.fileExists(atPath: cfg.copyWeChatApp) {
            actionBanner = "找不到副本 \(cfg.copyWeChatApp)，请先点击“安装/更新副本”"
            return
        }
        if !FileManager.default.fileExists(atPath: cfg.dylibPath) {
            actionBanner = "找不到 \(cfg.dylibPath)，请先在仓库执行 make agent"
            return
        }

        busyMessage = "正在停止旧进程..."
        await Task.detached {
            Self.terminateProcesses(patterns: [
                "WeChat-wxr.app/Contents/MacOS/WeChat",
                "/Applications/WeChat.app/Contents/MacOS/WeChat",
                "wxr.cli sendapi",
                "hermes_wx.cli serve",
            ])
            Self.cleanupStaleSockets()
        }.value

        busyMessage = "正在启动注入版微信..."
        do {
            let wxPid = try await Task.detached { try Self.launchInjectedWeChat(cfg: cfg) }.value
            spawnedPids.append(wxPid)
        } catch {
            actionBanner = "启动微信失败：\(error.localizedDescription)"
            return
        }

        busyMessage = "等待 wxagent socket 就绪..."
        _ = await waitUntil(timeoutSec: 10.0) {
            await Task.detached { Self.canConnectAgentSocket() }.value
        }

        busyMessage = "正在启动 sendapi (:\(cfg.sendapiPort))..."
        do {
            let sendPid = try await Task.detached { try Self.launchSendapi(cfg: cfg) }.value
            spawnedPids.append(sendPid)
        } catch {
            actionBanner = "启动 sendapi 失败：\(error.localizedDescription)"
            return
        }

        _ = await waitUntil(timeoutSec: 6.0) {
            await self.isPortReachable("\(cfg.sendapiBaseURL)/health")
        }

        busyMessage = "正在启动 hermes-wx (:\(cfg.hermesPort))..."
        do {
            let hermesPid = try await Task.detached { try Self.launchHermesWX(cfg: cfg) }.value
            spawnedPids.append(hermesPid)
        } catch {
            actionBanner = "启动 hermes-wx 失败：\(error.localizedDescription)"
            return
        }

        _ = await waitUntil(timeoutSec: 6.0) {
            await self.isPortReachable("\(cfg.hermesBaseURL)/health")
        }

        busyMessage = ""
        actionBanner = "全部服务已启动"
        webReloadToken = UUID()
        await refreshAll(includeLogs: true)
        if !health.hooked && health.selfWxid.isEmpty {
            actionBanner = "全部服务已启动，请在弹出的微信窗口完成登录"
            bringWeChatToFront()
        }
    }

    func stopAllServices() async {
        guard !isBusy else { return }
        isBusy = true
        busyMessage = "正在停止全部服务..."
        defer {
            isBusy = false
            busyMessage = ""
        }
        await Task.detached {
            Self.terminateProcesses(patterns: [
                "hermes_wx.cli serve",
                "wxr.cli sendapi",
                "WeChat-wxr.app/Contents/MacOS/WeChat",
            ])
            Self.cleanupStaleSockets()
        }.value
        spawnedPids.removeAll()
        actionBanner = "已停止全部服务"
        await refreshAll(includeLogs: true)
    }

    func terminateManagedOnQuitIfNeeded() {
        guard config.stopServicesOnQuit else { return }
        Self.terminateProcesses(patterns: [
            "hermes_wx.cli serve",
            "wxr.cli sendapi",
            "WeChat-wxr.app/Contents/MacOS/WeChat",
        ])
    }

    func bringWeChatToFront() {
        let copyURL = URL(fileURLWithPath: config.copyWeChatApp)
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleURL?.standardizedFileURL == copyURL.standardizedFileURL
                || ($0.executableURL?.path.contains("WeChat-wxr.app") == true)
        }) {
            app.activate(options: [.activateAllWindows])
            return
        }
        if let pid = health.copyWeChatPid,
           let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
        }
    }

    func installOrUpgradeCopy() async {
        guard !isBusy else { return }
        isBusy = true
        actionBanner = ""
        defer {
            isBusy = false
            busyMessage = ""
        }

        let cfg = self.config
        guard FileManager.default.fileExists(atPath: cfg.originalWeChatApp) else {
            actionBanner = "找不到原版微信：\(cfg.originalWeChatApp)"
            return
        }

        busyMessage = "正在运行 wxprobe 静态兼容性自检..."
        let probeResult = await Task.detached { Self.runWxProbeSync(cfg: cfg) }.value
        health.probeStatusText = probeResult.summary
        health.probeDetails = probeResult.details
        if !probeResult.ok {
            actionBanner = "wxprobe 校验未通过，暂不自动覆盖：\(probeResult.summary)"
            return
        }

        busyMessage = "正在退出运行中的微信..."
        await Task.detached {
            Self.terminateProcesses(patterns: [
                "WeChat-wxr.app/Contents/MacOS/WeChat",
                "/Applications/WeChat.app/Contents/MacOS/WeChat",
            ])
        }.value

        busyMessage = "正在复制微信副本（约 1.4GB）并执行 ad-hoc 重签..."
        let installRes = await Task.detached { Self.performDittoAndResign(cfg: cfg) }.value
        if installRes.ok {
            actionBanner = "副本更新并重签成功！正在启动微信（重签后需重新扫码登录一次）..."
            isBusy = false
            await startOrRestartAll()
        } else {
            actionBanner = "更新副本失败：\(installRes.message)"
        }
        await refreshAll(includeLogs: true)
    }

    func runWxProbeCheck() async {
        let cfg = self.config
        let res = await Task.detached { Self.runWxProbeSync(cfg: cfg) }.value
        health.probeStatusText = res.summary
        health.probeDetails = res.details
        actionBanner = res.ok ? "wxprobe 自检通过：\(res.summary)" : "wxprobe 自检异常：\(res.summary)"
    }

    func refreshMediaKeys(silent: Bool = false) async {
        guard let url = URL(string: "\(config.sendapiBaseURL)/api/media/keys?refresh=1") else { return }
        do {
            let (data, _) = try await session.data(from: url)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let hasAes = (obj["has_aes_key"] as? Bool) ?? false
                if !silent {
                    actionBanner = hasAes ? "已刷新并获取图片 AES 密钥" : "仍未获取到 AES 密钥（请确认微信已登录）"
                }
            }
        } catch {
            if !silent {
                actionBanner = "刷新密钥失败：\(error.localizedDescription)"
            }
        }
        if !silent {
            await refreshAll(includeLogs: false)
        }
    }

    // MARK: - Draft & Tool Approval Actions

    func approveDraft(_ id: Int, editedText: String? = nil) async {
        var body: [String: Any] = [:]
        if let editedText, !editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["reply_text"] = editedText
        }
        await postAction("\(config.hermesBaseURL)/api/drafts/\(id)/approve", body: body, successMsg: "草稿 #\(id) 已发送")
    }

    func rejectDraft(_ id: Int) async {
        await postAction("\(config.hermesBaseURL)/api/drafts/\(id)/reject", body: [:], successMsg: "草稿 #\(id) 已驳回")
    }

    func approveTool(_ id: Int) async {
        await postAction("\(config.hermesBaseURL)/api/approvals/\(id)/approve", body: ["note": "app"], successMsg: "工具审批 #\(id) 已批准")
    }

    func rejectTool(_ id: Int) async {
        await postAction("\(config.hermesBaseURL)/api/approvals/\(id)/reject", body: ["note": "app"], successMsg: "工具审批 #\(id) 已拒绝")
    }

    func updatePolicyMode(chat: String, mode: String) async {
        await postAction("\(config.hermesBaseURL)/api/policies", body: ["chat": chat, "mode": mode], successMsg: "已将 \(chat) 切换为 \(mode)")
    }

    func deletePolicy(chat: String) async {
        guard let encoded = chat.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(config.hermesBaseURL)/api/policies?chat=\(encoded)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        _ = try? await session.data(for: req)
        actionBanner = "已移除 \(chat) 的自定义策略"
        await refreshAll(includeLogs: false)
    }

    func createOrUpdatePolicy(chat: String, chatName: String, mode: String, note: String) async {
        await postAction(
            "\(config.hermesBaseURL)/api/policies",
            body: ["chat": chat, "chat_name": chatName, "mode": mode, "note": note],
            successMsg: "已保存会话策略：\(chatName.isEmpty ? chat : chatName)"
        )
    }

    func sendWeChatText(chat: String, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: "\(config.sendapiBaseURL)/api/send") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["chat": chat, "text": trimmed, "via": "core"])
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true, code < 400 {
                actionBanner = "消息已发送"
                await refreshAll(includeLogs: false)
                return true
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String {
                actionBanner = "发送失败：\(err)"
            } else {
                actionBanner = "发送返回 HTTP \(code)"
            }
        } catch {
            actionBanner = "发送失败：\(error.localizedDescription)"
        }
        return false
    }

    func callSendapi(method: String, path: String, jsonBody: String? = nil) async -> (status: Int, elapsedMs: Int, body: String) {
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(config.sendapiBaseURL)\(cleanPath)") else {
            return (0, 0, "{\"error\": \"无效路径\"}")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if method == "POST", let jsonBody, !jsonBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = jsonBody.data(using: .utf8)
        }
        let start = Date()
        do {
            let (data, resp) = try await session.data(for: req)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: pretty, encoding: .utf8) {
                return (code, ms, str)
            }
            return (code, ms, String(data: data, encoding: .utf8) ?? "")
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return (0, ms, "{\"error\": \"\(error.localizedDescription)\"}")
        }
    }

    func loadFriendsIfNeeded(force: Bool = false) async {
        if !force && !friends.isEmpty { return }
        guard let url = URL(string: "\(config.hermesBaseURL)/api/friends?limit=120") else { return }
        struct FriendsResp: Decodable { let friends: [FriendContact]? }
        if let (data, _) = try? await session.data(from: url),
           let dec = try? JSONDecoder().decode(FriendsResp.self, from: data) {
            self.friends = (dec.friends ?? []).filter { $0.kind != "system" && $0.kind != "official" }
        }
    }

    func loadKBDocs() async {
        guard let url = URL(string: "\(config.hermesBaseURL)/api/kb/docs") else { return }
        struct DocsResp: Decodable { let documents: [KBDocument]? }
        if let (data, _) = try? await session.data(from: url),
           let dec = try? JSONDecoder().decode(DocsResp.self, from: data) {
            self.kbDocs = dec.documents ?? []
        }
    }

    func searchKB(query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let url = URL(string: "\(config.hermesBaseURL)/api/kb/search") else {
            kbHits = []
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["q": q, "top_k": 8])
        struct SearchResp: Decodable { let hits: [KBHit]? }
        if let (data, _) = try? await session.data(for: req),
           let dec = try? JSONDecoder().decode(SearchResp.self, from: data) {
            self.kbHits = dec.hits ?? []
        }
    }

    func ingestKBText(source: String, title: String, collection: String, text: String) async {
        await postAction(
            "\(config.hermesBaseURL)/api/kb/ingest",
            body: ["source": source, "title": title, "collection": collection, "text": text],
            successMsg: "已导入知识文档：\(title)"
        )
        await loadKBDocs()
    }

    func deleteKBDoc(source: String, collection: String) async {
        guard let s = source.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let c = collection.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(config.hermesBaseURL)/api/kb?source=\(s)&collection=\(c)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        _ = try? await session.data(for: req)
        actionBanner = "已删除知识文档"
        await loadKBDocs()
    }

    func bindHermesWebhook() async {
        await postAction("\(config.hermesBaseURL)/api/bind-webhook", body: [:], successMsg: "已重新绑定 Webhook")
    }

    private func postAction(_ urlString: String, body: [String: Any], successMsg: String) async {
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true, code < 400 {
                actionBanner = successMsg
            } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let err = obj["error"] as? String {
                actionBanner = "操作失败：\(err)"
            } else {
                actionBanner = "操作返回 HTTP \(code)"
            }
        } catch {
            actionBanner = "请求失败：\(error.localizedDescription)"
        }
        await refreshAll(includeLogs: false)
    }

    // MARK: - Launch at Login & System Settings

    var launchAtLoginEnabled: Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard Bundle.main.bundleIdentifier != nil else {
            actionBanner = "仅在打包为 .app 后支持设置开机自启"
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            actionBanner = "设置开机自启失败：\(error.localizedDescription)"
        }
    }

    func openSystemPrivacySettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - HTTP Polling Helpers

    private struct SendapiSnapshot: Sendable {
        var reachable = false
        var agentAlive = false
        var hooked = false
        var selfWxid = ""
        var seq = 0
        var hasAesKey = false
        var hasXorKey = false
        var lastError = ""
        var webhookBound = false
        var webhookSent = 0
        var webhookFailed = 0
    }

    private func fetchSendapiHealth(cfg: AppConfig) async -> SendapiSnapshot {
        var snap = SendapiSnapshot()
        guard let syncURL = URL(string: "\(cfg.sendapiBaseURL)/api/sync/status"),
              let whURL = URL(string: "\(cfg.sendapiBaseURL)/api/webhook"),
              let keyURL = URL(string: "\(cfg.sendapiBaseURL)/api/media/keys") else {
            return snap
        }

        if let (data, resp) = try? await session.data(from: syncURL),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            snap.reachable = true
            snap.agentAlive = (obj["agent_alive"] as? Bool) ?? false
            if let hub = obj["hub"] as? [String: Any] {
                snap.hooked = (hub["hooked"] as? Bool) ?? false
                snap.selfWxid = (hub["self_wxid"] as? String) ?? ""
                snap.seq = (hub["seq"] as? Int) ?? 0
                snap.lastError = (hub["last_error"] as? String) ?? ""
            }
        }

        guard snap.reachable else { return snap }

        if let (data, _) = try? await session.data(from: whURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let enabled = (obj["enabled"] as? Bool) ?? false
            let urls = (obj["urls"] as? [String]) ?? []
            snap.webhookBound = enabled && !urls.isEmpty
            if let stats = obj["stats"] as? [String: Any] {
                snap.webhookSent = (stats["sent"] as? Int) ?? 0
                snap.webhookFailed = (stats["failed"] as? Int) ?? 0
            }
        }

        if let (data, _) = try? await session.data(from: keyURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            snap.hasAesKey = (obj["has_aes_key"] as? Bool) ?? false
            snap.hasXorKey = (obj["has_xor_key"] as? Bool) ?? false
        }

        return snap
    }

    private struct HermesSnapshot: Sendable {
        var reachable = false
        var drafts: [PendingDraft] = []
        var approvals: [PendingApproval] = []
        var events: [RecentMessageEvent] = []
        var policies: [ChatPolicy] = []
        var totalEventsCount = 0
        var totalKBDocsCount = 0
        var totalPendingDraftsCount = 0
        var totalPendingApprovalsCount = 0
    }

    private func fetchHermesData(cfg: AppConfig) async -> HermesSnapshot {
        var snap = HermesSnapshot()
        guard let healthURL = URL(string: "\(cfg.hermesBaseURL)/health"),
              let draftsURL = URL(string: "\(cfg.hermesBaseURL)/api/drafts?status=pending&limit=50"),
              let appURL = URL(string: "\(cfg.hermesBaseURL)/api/approvals?status=pending&limit=30"),
              let eventsURL = URL(string: "\(cfg.hermesBaseURL)/api/events?limit=50"),
              let policiesURL = URL(string: "\(cfg.hermesBaseURL)/api/policies") else {
            return snap
        }

        if let (data, resp) = try? await session.data(from: healthURL),
           (resp as? HTTPURLResponse)?.statusCode == 200 {
            snap.reachable = true
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let stats = obj["stats"] as? [String: Any] {
                snap.totalEventsCount = (stats["events"] as? Int) ?? 0
                snap.totalKBDocsCount = (stats["kb_docs"] as? Int) ?? (stats["kb_documents"] as? Int) ?? 0
                snap.totalPendingDraftsCount = (stats["pending_drafts"] as? Int) ?? 0
                snap.totalPendingApprovalsCount = (stats["pending_approvals"] as? Int) ?? 0
            }
        }
        guard snap.reachable else { return snap }

        struct DraftResp: Decodable { let drafts: [PendingDraft]? }
        struct ApprovalResp: Decodable { let approvals: [PendingApproval]? }
        struct EventsResp: Decodable { let events: [RecentMessageEvent]? }
        struct PoliciesResp: Decodable { let policies: [ChatPolicy]? }

        if let (data, _) = try? await session.data(from: draftsURL),
           let dec = try? JSONDecoder().decode(DraftResp.self, from: data) {
            snap.drafts = dec.drafts ?? []
        }
        if let (data, _) = try? await session.data(from: appURL),
           let dec = try? JSONDecoder().decode(ApprovalResp.self, from: data) {
            snap.approvals = dec.approvals ?? []
        }
        if let (data, _) = try? await session.data(from: eventsURL),
           let dec = try? JSONDecoder().decode(EventsResp.self, from: data) {
            snap.events = dec.events ?? []
        }
        if let (data, _) = try? await session.data(from: policiesURL),
           let dec = try? JSONDecoder().decode(PoliciesResp.self, from: data) {
            snap.policies = dec.policies ?? []
        }
        return snap
    }

    private func isPortReachable(_ urlStr: String) async -> Bool {
        guard let url = URL(string: urlStr) else { return false }
        if let (_, resp) = try? await session.data(from: url),
           let http = resp as? HTTPURLResponse {
            return http.statusCode == 200
        }
        return false
    }

    private func waitUntil(timeoutSec: Double, check: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if await check() { return true }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return false
    }

    // MARK: - Non-isolated OS / Subprocess Helpers

    private nonisolated static func runCmd(_ exe: String, _ args: [String], cwd: String? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let cwd {
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private nonisolated static func inspectProcesses(cfg: AppConfig) -> (
        originalRunning: Bool,
        copyRunning: Bool,
        copyInjected: Bool,
        copyPid: Int32?,
        copyStartDate: Date?
    ) {
        let origBin = (cfg.originalWeChatApp as NSString).appendingPathComponent("Contents/MacOS/WeChat")
        let (rcOrig, outOrig) = runCmd("/usr/bin/pgrep", ["-f", origBin])
        let origRunning = (rcOrig == 0 && !outOrig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let copyBin = "WeChat-wxr.app/Contents/MacOS/WeChat"
        let (rcCopy, outCopy) = runCmd("/usr/bin/pgrep", ["-f", copyBin])
        var copyPid: Int32? = nil
        var copyInjected = false
        var copyStartDate: Date? = nil

        if rcCopy == 0 {
            let pids = outCopy
                .split(whereSeparator: \.isNewline)
                .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            for pid in pids {
                let (_, cmdOut) = runCmd("/bin/ps", ["-p", "\(pid)", "-ww", "-o", "command="])
                let trimmed = cmdOut.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.contains("WeChat-wxr.app/Contents/MacOS/WeChat") && !trimmed.contains("Helper") {
                    copyPid = pid
                    copyInjected = trimmed.contains("--wxr-agent")
                    let (_, lstartOut) = runCmd("/bin/ps", ["-p", "\(pid)", "-o", "lstart="])
                    copyStartDate = parsePsLstart(lstartOut.trimmingCharacters(in: .whitespacesAndNewlines))
                    break
                }
            }
        }
        return (origRunning, copyPid != nil, copyInjected, copyPid, copyStartDate)
    }

    private nonisolated static func parsePsLstart(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return df.date(from: collapsed)
    }

    private nonisolated static func inspectVersionsAndDylib(cfg: AppConfig) -> (
        orig: WeChatVersionInfo,
        copy: WeChatVersionInfo,
        dylibDate: Date?
    ) {
        let orig = readAppVersion(cfg.originalWeChatApp)
        let copy = readAppVersion(cfg.copyWeChatApp)
        var dylibDate: Date? = nil
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cfg.dylibPath) {
            dylibDate = attrs[.modificationDate] as? Date
        }
        return (orig, copy, dylibDate)
    }

    private nonisolated static func readAppVersion(_ appPath: String) -> WeChatVersionInfo {
        let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
        guard FileManager.default.fileExists(atPath: plistPath),
              let dict = NSDictionary(contentsOfFile: plistPath) else {
            return WeChatVersionInfo(exists: false)
        }
        let short = (dict["CFBundleShortVersionString"] as? String) ?? ""
        let build = (dict["CFBundleVersion"] as? String) ?? ""
        return WeChatVersionInfo(exists: true, shortVersion: short, buildVersion: build)
    }

    private nonisolated static func inspectPermissions(cfg: AppConfig) -> PermissionStatus {
        let ax = AXIsProcessTrusted()
        let containerPath = NSHomeDirectory() + "/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
        let readable = FileManager.default.isReadableFile(atPath: containerPath)
            || ((try? FileManager.default.contentsOfDirectory(atPath: containerPath)) != nil)
        return PermissionStatus(
            accessibilityTrusted: ax,
            wechatContainerReadable: readable,
            originalWeChatExists: FileManager.default.fileExists(atPath: cfg.originalWeChatApp),
            dylibExists: FileManager.default.fileExists(atPath: cfg.dylibPath),
            pythonExists: FileManager.default.fileExists(atPath: cfg.pythonBin)
        )
    }

    private nonisolated static func terminateProcesses(patterns: [String]) {
        for pat in patterns {
            _ = runCmd("/usr/bin/pkill", ["-TERM", "-f", pat])
        }
        for _ in 0..<18 {
            var anyAlive = false
            for pat in patterns {
                let (rc, _) = runCmd("/usr/bin/pgrep", ["-f", pat])
                if rc == 0 {
                    anyAlive = true
                    break
                }
            }
            if !anyAlive { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        for pat in patterns {
            _ = runCmd("/usr/bin/pkill", ["-KILL", "-f", pat])
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    private nonisolated static func cleanupStaleSockets() {
        let fm = FileManager.default
        let cands = [
            NSHomeDirectory() + "/Library/Containers/com.tencent.xinWeChat/Data/tmp/wxagent.sock",
            "/tmp/wxagent.sock",
            (NSTemporaryDirectory() as NSString).appendingPathComponent("wxagent.sock"),
        ]
        for s in cands where fm.fileExists(atPath: s) {
            try? fm.removeItem(atPath: s)
        }
    }

    private nonisolated static func canConnectAgentSocket() -> Bool {
        let cands = [
            NSHomeDirectory() + "/Library/Containers/com.tencent.xinWeChat/Data/tmp/wxagent.sock",
            (NSTemporaryDirectory() as NSString).appendingPathComponent("wxagent.sock"),
        ]
        for p in cands where FileManager.default.fileExists(atPath: p) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            if fd < 0 { continue }
            defer { close(fd) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(p.utf8)
            if bytes.count >= MemoryLayout.size(ofValue: addr.sun_path) { continue }
            withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
                rawPtr.copyBytes(from: bytes)
                rawPtr[bytes.count] = 0
            }
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 { return true }
        }
        return false
    }

    private nonisolated static func launchInjectedWeChat(cfg: AppConfig) throws -> Int32 {
        let exe = (cfg.copyWeChatApp as NSString).appendingPathComponent("Contents/MacOS/WeChat")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["--wxr-agent"]
        var env = ProcessInfo.processInfo.environment
        env["DYLD_INSERT_LIBRARIES"] = cfg.dylibPath
        p.environment = env

        FileManager.default.createFile(atPath: "/tmp/wechat-wxr.log", contents: nil)
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: "/tmp/wechat-wxr.log"))
        try fh.truncate(atOffset: 0)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        try p.run()
        return p.processIdentifier
    }

    private nonisolated static func launchSendapi(cfg: AppConfig) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cfg.pythonBin)
        p.arguments = ["-m", "wxr.cli", "sendapi", "--host", "127.0.0.1", "--port", "\(cfg.sendapiPort)"]
        p.currentDirectoryURL = URL(fileURLWithPath: cfg.wxrRepoPath)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = (cfg.wxrRepoPath as NSString).appendingPathComponent("src")
        p.environment = env

        FileManager.default.createFile(atPath: "/tmp/wxr-sendapi.log", contents: nil)
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: "/tmp/wxr-sendapi.log"))
        try fh.truncate(atOffset: 0)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        try p.run()
        return p.processIdentifier
    }

    private nonisolated static func launchHermesWX(cfg: AppConfig) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cfg.pythonBin)
        p.arguments = ["-m", "hermes_wx.cli", "serve", "--port", "\(cfg.hermesPort)", "--bind-webhook"]
        p.currentDirectoryURL = URL(fileURLWithPath: cfg.hermesRepoPath)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = (cfg.hermesRepoPath as NSString).appendingPathComponent("src")
        p.environment = env

        FileManager.default.createFile(atPath: "/tmp/hermes-wx.log", contents: nil)
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: "/tmp/hermes-wx.log"))
        try fh.truncate(atOffset: 0)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        try p.run()
        return p.processIdentifier
    }

    private nonisolated static func runWxProbeSync(cfg: AppConfig) -> (ok: Bool, summary: String, details: [String]) {
        let probeBin = cfg.wxprobePath
        let dylibTarget = (cfg.originalWeChatApp as NSString).appendingPathComponent("Contents/Resources/wechat.dylib")
        guard FileManager.default.fileExists(atPath: probeBin) else {
            return (true, "未编译 wxprobe，跳过静态校验", [])
        }
        guard FileManager.default.fileExists(atPath: dylibTarget) else {
            return (false, "找不到 \(dylibTarget)", [])
        }
        let (rc, out) = runCmd(probeBin, [dylibTarget])
        let lines = out.split(whereSeparator: \.isNewline).map(String.init)
        let slotLines = lines.filter { $0.contains("[ OK ]") || $0.contains("[FAIL]") || $0.contains("[ERR]") }
        let okCount = lines.filter { $0.contains("[ OK ]") }.count
        let failLines = lines.filter { $0.contains("[FAIL]") || $0.contains("[ERR]") }
        if rc == 0 && failLines.isEmpty {
            return (true, "通过（\(okCount) 项关键槽位定位正常）", slotLines)
        }
        return (false, failLines.first ?? "exit=\(rc)", slotLines)
    }

    private nonisolated static func performDittoAndResign(cfg: AppConfig) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let dst = cfg.copyWeChatApp
        let dstParent = (dst as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dstParent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst) {
            do {
                try fm.removeItem(atPath: dst)
            } catch {
                return (false, "删除旧副本失败：\(error.localizedDescription)")
            }
        }
        let (rcDitto, outDitto) = runCmd("/usr/bin/ditto", [cfg.originalWeChatApp, dst])
        if rcDitto != 0 {
            return (false, "ditto 复制失败：\(outDitto)")
        }
        let (rcDeep, outDeep) = runCmd("/usr/bin/codesign", [
            "--force", "--deep", "--sign", "-", "--options", "runtime",
            "--entitlements", cfg.entitlementsPath, dst,
        ])
        if rcDeep != 0 {
            return (false, "codesign --deep 失败：\(outDeep)")
        }
        let binPath = (dst as NSString).appendingPathComponent("Contents/MacOS/WeChat")
        let (rcBin, outBin) = runCmd("/usr/bin/codesign", [
            "--force", "--sign", "-", "--options", "runtime",
            "--entitlements", cfg.entitlementsPath, binPath,
        ])
        if rcBin != 0 {
            return (false, "codesign 主程序失败：\(outBin)")
        }
        return (true, "ok")
    }

    private nonisolated static func tailFile(_ path: String, maxBytes: Int = 16_000) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "（暂无日志：\(path)）" }
        defer { try? fh.close() }
        let end = (try? fh.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        let data = (try? fh.readToEnd()) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
