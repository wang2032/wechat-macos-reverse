import AppKit
import Foundation
@preconcurrency import UserNotifications

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    var onApproveDraft: ((Int) -> Void)?
    var onRejectDraft: ((Int) -> Void)?
    var onApproveTool: ((Int) -> Void)?
    var onRejectTool: ((Int) -> Void)?
    var onOpenConsole: (() -> Void)?

    private var isBundledApp: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    private var configured = false

    func configure() {
        guard isBundledApp, !configured else { return }
        configured = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let approveDraft = UNNotificationAction(identifier: "APPROVE_DRAFT", title: "直接发送", options: [])
        let rejectDraft = UNNotificationAction(identifier: "REJECT_DRAFT", title: "驳回", options: [.destructive])
        let openUI = UNNotificationAction(identifier: "OPEN_UI", title: "打开控制台", options: [.foreground])
        let draftCat = UNNotificationCategory(
            identifier: "HERMES_DRAFT",
            actions: [approveDraft, rejectDraft, openUI],
            intentIdentifiers: [],
            options: []
        )

        let approveTool = UNNotificationAction(identifier: "APPROVE_TOOL", title: "批准执行", options: [])
        let rejectTool = UNNotificationAction(identifier: "REJECT_TOOL", title: "拒绝", options: [.destructive])
        let toolCat = UNNotificationCategory(
            identifier: "HERMES_TOOL",
            actions: [approveTool, rejectTool, openUI],
            intentIdentifiers: [],
            options: []
        )

        center.setNotificationCategories([draftCat, toolCat])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notifyDraft(_ draft: PendingDraft) {
        guard isBundledApp else { return }
        configure()

        let content = UNMutableNotificationContent()
        content.title = "待审批草稿：\(draft.displayTitle)"
        let reply = (draft.replyText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trigger = (draft.triggerText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        content.subtitle = trigger.isEmpty ? "Hermes-WX 拟稿" : "来信：\(String(trigger.prefix(60)))"
        content.body = reply.isEmpty ? "请在控制台查看草稿内容" : String(reply.prefix(160))
        content.sound = .default
        content.categoryIdentifier = "HERMES_DRAFT"
        content.userInfo = ["kind": "draft", "id": draft.id]

        let req = UNNotificationRequest(identifier: "draft-\(draft.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func notifyApproval(_ approval: PendingApproval) {
        guard isBundledApp else { return }
        configure()

        let content = UNMutableNotificationContent()
        content.title = "高风险工具审批：\(approval.toolName)"
        content.subtitle = (approval.chat ?? "").isEmpty ? "Hermes-WX 工具执行确认" : "会话：\(approval.chat ?? "")"
        content.body = (approval.reason ?? "").isEmpty ? "请求执行 \(approval.toolName)" : (approval.reason ?? "")
        content.sound = .default
        content.categoryIdentifier = "HERMES_TOOL"
        content.userInfo = ["kind": "approval", "id": approval.id]

        let req = UNNotificationRequest(identifier: "approval-\(approval.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionId = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        let itemId = info["id"] as? Int ?? 0

        Task { @MainActor in
            switch actionId {
            case "APPROVE_DRAFT":
                if itemId > 0 { self.onApproveDraft?(itemId) }
            case "REJECT_DRAFT":
                if itemId > 0 { self.onRejectDraft?(itemId) }
            case "APPROVE_TOOL":
                if itemId > 0 { self.onApproveTool?(itemId) }
            case "REJECT_TOOL":
                if itemId > 0 { self.onRejectTool?(itemId) }
            default:
                self.onOpenConsole?()
            }
        }
        completionHandler()
    }
}
