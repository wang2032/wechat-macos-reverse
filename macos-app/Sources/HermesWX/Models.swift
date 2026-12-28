import Foundation
import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable {
    case daily = "日常工作台"
    case assistant = "AI 助手配置"
    case engine = "底层与运维"

    var id: String { rawValue }
}

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    // 日常工作台
    case overview
    case inbox
    case messages
    // AI 助手配置
    case policies
    case knowledge
    case insights
    // 底层与运维
    case sendapi
    case diagnostics
    case settings

    var id: String { rawValue }

    var section: SidebarSection {
        switch self {
        case .overview, .inbox, .messages: return .daily
        case .policies, .knowledge, .insights: return .assistant
        case .sendapi, .diagnostics, .settings: return .engine
        }
    }

    var title: String {
        switch self {
        case .overview: return "运行总览"
        case .inbox: return "待办审批"
        case .messages: return "消息与发送"
        case .policies: return "会话策略"
        case .knowledge: return "知识库"
        case .insights: return "心情与轨迹"
        case .sendapi: return "协议调试"
        case .diagnostics: return "系统诊断"
        case .settings: return "偏好设置"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "point.3.connected.trianglepath.dotted"
        case .inbox: return "tray.full"
        case .messages: return "bubble.left.and.bubble.right"
        case .policies: return "slider.horizontal.3"
        case .knowledge: return "books.vertical"
        case .insights: return "sparkles.rectangle.stack"
        case .sendapi: return "terminal"
        case .diagnostics: return "wrench.and.screwdriver"
        case .settings: return "gearshape"
        }
    }

    static func items(in section: SidebarSection) -> [SidebarItem] {
        allCases.filter { $0.section == section }
    }
}

enum DiagnosticsSubTab: Int, CaseIterable, Identifiable {
    case copy = 0
    case permissions = 1
    case logs = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .copy: return "副本与重签"
        case .permissions: return "权限自检"
        case .logs: return "运行日志"
        }
    }
}

enum OverallReadiness: Equatable {
    case stopped
    case starting
    case conflictOriginalWeChat
    case needsCopyInstall
    case needsCopyResign
    case needsWeChatRestartForDylib
    case needsLogin
    case missingAesKey
    case ready

    var label: String {
        switch self {
        case .stopped: return "服务未就绪"
        case .starting: return "正在处理..."
        case .conflictOriginalWeChat: return "原版微信冲突"
        case .needsCopyInstall: return "未安装微信副本"
        case .needsCopyResign: return "微信已升级，需重签副本"
        case .needsWeChatRestartForDylib: return "dylib 已更新，建议重启"
        case .needsLogin: return "等待微信登录"
        case .missingAesKey: return "已登录，待获取图片密钥"
        case .ready: return "全链路运行正常"
        }
    }

    var shortLabel: String {
        switch self {
        case .ready: return "运行正常"
        case .starting: return "处理中"
        case .conflictOriginalWeChat: return "微信冲突"
        case .needsCopyInstall: return "缺副本"
        case .needsCopyResign: return "需重签"
        case .needsWeChatRestartForDylib: return "待重启"
        case .needsLogin: return "待扫码"
        case .missingAesKey: return "缺密钥"
        case .stopped: return "未就绪"
        }
    }

    var color: Color {
        switch self {
        case .ready: return Color(red: 0.09, green: 0.64, blue: 0.29)
        case .starting, .needsLogin, .missingAesKey, .needsWeChatRestartForDylib:
            return Color(red: 0.85, green: 0.47, blue: 0.02)
        case .stopped, .conflictOriginalWeChat, .needsCopyInstall, .needsCopyResign:
            return Color(red: 0.86, green: 0.15, blue: 0.15)
        }
    }

    var symbolName: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .starting: return "arrow.triangle.2.circlepath.circle.fill"
        case .needsLogin, .missingAesKey, .needsWeChatRestartForDylib: return "exclamationmark.circle.fill"
        case .conflictOriginalWeChat, .needsCopyInstall, .needsCopyResign, .stopped: return "xmark.circle.fill"
        }
    }
}

struct AppConfig: Codable, Equatable, Sendable {
    var wxrRepoPath: String = "/Users/joey/10x_warehome/wechat-macos-reverse"
    var hermesRepoPath: String = "/Users/joey/10x_warehome/hermes-wx"
    var pythonBin: String = "/opt/homebrew/bin/python3"
    var originalWeChatApp: String = "/Applications/WeChat.app"
    var copyWeChatApp: String = NSHomeDirectory() + "/Applications/WeChat-wxr.app"
    var sendapiPort: Int = 8779
    var hermesPort: Int = 9000
    var stopServicesOnQuit: Bool = false
    var autoRefreshKeysOnLogin: Bool = true
    var enableNotifications: Bool = true

    var dylibPath: String {
        (wxrRepoPath as NSString).appendingPathComponent("build/wxagent.dylib")
    }

    var wxprobePath: String {
        (wxrRepoPath as NSString).appendingPathComponent("build/wxprobe")
    }

    var entitlementsPath: String {
        (wxrRepoPath as NSString).appendingPathComponent("tools/wxagent.entitlements")
    }

    var sendapiBaseURL: String { "http://127.0.0.1:\(sendapiPort)" }
    var hermesBaseURL: String { "http://127.0.0.1:\(hermesPort)" }

    static let defaultsKey = "HermesWX.AppConfig.v1"

    static func load() -> AppConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return cfg
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct PendingDraft: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let chat: String
    let chatName: String?
    let senderName: String?
    let triggerText: String?
    let replyText: String?
    let status: String?
    let createdAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, chat
        case chatName = "chat_name"
        case senderName = "sender_name"
        case triggerText = "trigger_text"
        case replyText = "reply_text"
        case status
        case createdAt = "created_at"
    }

    var displayTitle: String {
        let name = (chatName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? chat : name
    }

    var isGroup: Bool { chat.hasSuffix("@chatroom") }
}

struct PendingApproval: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let toolName: String
    let chat: String?
    let reason: String?
    let status: String?
    let createdAt: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case toolName = "tool_name"
        case chat, reason, status
        case createdAt = "created_at"
    }
}

struct RecentMessageEvent: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let ts: Int
    let chat: String
    let chatName: String?
    let sender: String?
    let senderName: String?
    let kind: String?
    let text: String?
    let mine: Int?
    let action: String?

    enum CodingKeys: String, CodingKey {
        case id, ts, chat
        case chatName = "chat_name"
        case sender
        case senderName = "sender_name"
        case kind, text, mine, action
    }

    var displayChat: String {
        let name = (chatName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? chat : name
    }

    var displaySender: String {
        let s = (senderName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { return s }
        return sender ?? ""
    }

    var isMine: Bool { (mine ?? 0) != 0 }
    var isGroup: Bool { chat.hasSuffix("@chatroom") }

    var formattedTime: String {
        let d = Date(timeIntervalSince1970: TimeInterval(ts))
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df.string(from: d)
    }
}

struct ChatPolicy: Identifiable, Codable, Equatable, Sendable {
    let chat: String
    let chatName: String?
    let mode: String
    let note: String?
    let profile: String?

    var id: String { chat }

    enum CodingKeys: String, CodingKey {
        case chat
        case chatName = "chat_name"
        case mode, note, profile
    }

    var isGroup: Bool { chat.hasSuffix("@chatroom") }

    var displayName: String {
        let name = (chatName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? chat : name
    }

    var modeColor: Color {
        switch mode {
        case "auto": return Color(red: 0.09, green: 0.64, blue: 0.29)
        case "draft": return Color(red: 0.15, green: 0.39, blue: 0.92)
        default: return .secondary
        }
    }
}

struct FriendContact: Identifiable, Codable, Equatable, Sendable {
    let wxid: String
    let kind: String?
    let nickname: String?
    let remark: String?

    var id: String { wxid }

    var displayName: String {
        let r = (remark ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty { return r }
        let n = (nickname ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? wxid : n
    }

    var isGroup: Bool {
        kind == "group" || wxid.hasSuffix("@chatroom")
    }
}

struct KBDocument: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let source: String
    let collection: String?
    let title: String?
    let docType: String?
    let chunkCount: Int?
    let charCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, source, collection, title
        case docType = "doc_type"
        case chunkCount = "chunk_count"
        case charCount = "char_count"
    }

    var displayTitle: String {
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return (source as NSString).lastPathComponent
    }
}

struct KBHit: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let title: String?
    let headingPath: String?
    let collection: String?
    let score: Double?
    let content: String?

    enum CodingKeys: String, CodingKey {
        case id, title, collection, score, content
        case headingPath = "heading_path"
    }
}

struct WeChatVersionInfo: Equatable, Sendable {
    var exists: Bool = false
    var shortVersion: String = ""
    var buildVersion: String = ""

    var display: String {
        if !exists { return "未安装" }
        if shortVersion.isEmpty && buildVersion.isEmpty { return "未知版本" }
        if buildVersion.isEmpty || buildVersion == shortVersion { return shortVersion }
        return "\(shortVersion) (\(buildVersion))"
    }
}

struct PermissionStatus: Equatable, Sendable {
    var accessibilityTrusted: Bool = false
    var wechatContainerReadable: Bool = false
    var originalWeChatExists: Bool = false
    var dylibExists: Bool = false
    var pythonExists: Bool = false
}

struct ServiceHealth: Equatable, Sendable {
    var originalWeChatRunning: Bool = false
    var copyWeChatRunning: Bool = false
    var copyWeChatInjected: Bool = false
    var copyWeChatPid: Int32? = nil
    var copyWeChatStartDate: Date? = nil

    var sendapiReachable: Bool = false
    var agentAlive: Bool = false
    var hooked: Bool = false
    var selfWxid: String = ""
    var seq: Int = 0
    var hasAesKey: Bool = false
    var hasXorKey: Bool = false
    var lastAgentError: String = ""

    var hermesReachable: Bool = false
    var webhookBound: Bool = false
    var webhookSent: Int = 0
    var webhookFailed: Int = 0
    var totalEventsCount: Int = 0
    var totalKBDocsCount: Int = 0
    var totalPendingDraftsCount: Int = 0
    var totalPendingApprovalsCount: Int = 0

    var origVersion: WeChatVersionInfo = WeChatVersionInfo()
    var copyVersion: WeChatVersionInfo = WeChatVersionInfo()
    var dylibModDate: Date? = nil
    var probeStatusText: String = "未检测"
    var probeDetails: [String] = []

    var dylibNewerThanWeChatProcess: Bool {
        guard let dylibDate = dylibModDate, let procDate = copyWeChatStartDate else {
            return false
        }
        return dylibDate > procDate.addingTimeInterval(2.0)
    }

    var versionMismatch: Bool {
        guard origVersion.exists, copyVersion.exists else { return false }
        return origVersion.shortVersion != copyVersion.shortVersion
            || origVersion.buildVersion != copyVersion.buildVersion
    }

    func computeReadiness(isBusy: Bool) -> OverallReadiness {
        if isBusy { return .starting }
        if originalWeChatRunning { return .conflictOriginalWeChat }
        if !copyVersion.exists { return .needsCopyInstall }
        if versionMismatch { return .needsCopyResign }
        if !copyWeChatRunning || !sendapiReachable || !hermesReachable || !agentAlive {
            return .stopped
        }
        if dylibNewerThanWeChatProcess { return .needsWeChatRestartForDylib }
        if !hooked && selfWxid.isEmpty { return .needsLogin }
        if !hasAesKey { return .missingAesKey }
        return .ready
    }
}
