import SwiftUI

private enum InboxItemSelection: Hashable {
    case draft(Int)
    case approval(Int)
}

struct InboxView: View {
    @Bindable var pm: ProcessManager
    @State private var filterMode = 0 // 0 全部, 1 草稿, 2 工具
    @State private var selection: InboxItemSelection? = nil
    @State private var editedReplies: [Int: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            // Slim Header Bar
            HStack {
                PageHeader(
                    title: "待办审批",
                    subtitle: "共 \(pm.pendingCount) 项待处理（草稿 \(pm.health.totalPendingDraftsCount > 0 ? pm.health.totalPendingDraftsCount : pm.pendingDrafts.count) · 工具 \(pm.pendingApprovals.count)）"
                )
                Spacer()
                Picker("", selection: $filterMode) {
                    Text("全部").tag(0)
                    Text("草稿").tag(1)
                    Text("工具").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 190)

                Button {
                    Task { await pm.refreshAll(includeLogs: false) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            if visibleApprovals.isEmpty && visibleDrafts.isEmpty {
                emptyInboxView
            } else {
                HSplitView {
                    masterList
                        .frame(minWidth: 250, idealWidth: 285, maxWidth: 340)

                    detailPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(AppPalette.canvas)
        .onAppear { ensureValidSelection() }
        .onChange(of: pm.pendingDrafts) { _, _ in ensureValidSelection() }
        .onChange(of: pm.pendingApprovals) { _, _ in ensureValidSelection() }
    }

    private var visibleDrafts: [PendingDraft] {
        filterMode == 2 ? [] : pm.pendingDrafts
    }

    private var visibleApprovals: [PendingApproval] {
        filterMode == 1 ? [] : pm.pendingApprovals
    }

    private func ensureValidSelection() {
        switch selection {
        case .approval(let id) where visibleApprovals.contains(where: { $0.id == id }):
            return
        case .draft(let id) where visibleDrafts.contains(where: { $0.id == id }):
            return
        default:
            if let firstApp = visibleApprovals.first {
                selection = .approval(firstApp.id)
            } else if let firstDraft = visibleDrafts.first {
                selection = .draft(firstDraft.id)
            } else {
                selection = nil
            }
        }
    }

    // MARK: - Master List

    private var masterList: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(visibleApprovals) { app in
                    let isSel = selection == .approval(app.id)
                    Button {
                        selection = .approval(app.id)
                    } label: {
                        HStack(spacing: 10) {
                            IconBadge(symbol: "exclamationmark.shield.fill", color: .orange, size: 28, iconSize: 13)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.toolName)
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(AppPalette.ink)
                                    .lineLimit(1)
                                Text(app.reason ?? "工具执行确认")
                                    .font(.system(size: 11))
                                    .foregroundStyle(AppPalette.muted)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSel ? Color.accentColor.opacity(0.11) : AppPalette.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(isSel ? Color.accentColor.opacity(0.45) : AppPalette.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }

                ForEach(visibleDrafts) { draft in
                    let isSel = selection == .draft(draft.id)
                    Button {
                        selection = .draft(draft.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(draft.isGroup ? Color.indigo : Color.blue)
                                    .frame(width: 7, height: 7)
                                Text(draft.displayTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(AppPalette.ink)
                                    .lineLimit(1)
                                Spacer()
                                Text("#\(draft.id)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(AppPalette.muted)
                            }
                            Text((draft.replyText ?? draft.triggerText ?? "").replacingOccurrences(of: "\n", with: " "))
                                .font(.system(size: 11))
                                .foregroundStyle(AppPalette.muted)
                                .lineLimit(2)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSel ? Color.accentColor.opacity(0.11) : AppPalette.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(isSel ? Color.accentColor.opacity(0.45) : AppPalette.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
        }
        .background(AppPalette.canvas)
    }

    // MARK: - Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        switch selection {
        case .approval(let id):
            if let app = visibleApprovals.first(where: { $0.id == id }) {
                approvalDetail(app)
            } else {
                placeholderDetail
            }
        case .draft(let id):
            if let draft = visibleDrafts.first(where: { $0.id == id }) {
                draftDetail(draft)
            } else {
                placeholderDetail
            }
        case .none:
            placeholderDetail
        }
    }

    private func draftDetail(_ draft: PendingDraft) -> some View {
        let binding = Binding<String>(
            get: { editedReplies[draft.id] ?? (draft.replyText ?? "") },
            set: { editedReplies[draft.id] = $0 }
        )

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SurfaceCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            IconBadge(
                                symbol: draft.isGroup ? "person.3.fill" : "person.fill",
                                color: draft.isGroup ? .indigo : .blue,
                                size: 36,
                                iconSize: 15
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(draft.displayTitle)
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(AppPalette.ink)
                                    StatusPill(
                                        text: draft.isGroup ? "群聊" : "私聊",
                                        color: draft.isGroup ? .indigo : .blue,
                                        showDot: false
                                    )
                                }
                                Text("\(draft.senderName ?? "") · \(draft.chat)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(AppPalette.muted)
                            }
                            Spacer()
                            Text("#\(draft.id)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(AppPalette.muted)
                        }

                        if let trigger = draft.triggerText, !trigger.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("对方来信")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(AppPalette.muted)
                                Text(trigger)
                                    .font(.system(size: 13))
                                    .foregroundStyle(AppPalette.ink)
                                    .textSelection(.enabled)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(AppPalette.subtleFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("拟回复内容（可直接修改）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(AppPalette.muted)
                            TextEditor(text: binding)
                                .font(.system(size: 13.5))
                                .scrollContentBackground(.hidden)
                                .padding(10)
                                .frame(minHeight: 140, maxHeight: 240)
                                .background(AppPalette.subtleFill)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(AppPalette.border, lineWidth: 1)
                                )
                        }

                        HStack {
                            Button("驳回") {
                                Task { await pm.rejectDraft(draft.id) }
                            }
                            .controlSize(.large)

                            Spacer()

                            Button {
                                let text = editedReplies[draft.id]
                                Task { await pm.approveDraft(draft.id, editedText: text) }
                            } label: {
                                Label("批准并发送 (⌘↩)", systemImage: "paperplane.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(AppPalette.canvas)
    }

    private func approvalDetail(_ app: PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SurfaceCard(padding: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        IconBadge(symbol: "exclamationmark.shield.fill", color: .orange, size: 40, iconSize: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.toolName)
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .foregroundStyle(AppPalette.ink)
                            if let chat = app.chat, !chat.isEmpty {
                                Text("关联会话：\(chat)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppPalette.muted)
                            }
                        }
                    }

                    Text(app.reason ?? "请求执行敏感工具操作，请确认是否放行。")
                        .font(.system(size: 13))
                        .foregroundStyle(AppPalette.ink)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.subtleFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    HStack {
                        Button("拒绝") {
                            Task { await pm.rejectTool(app.id) }
                        }
                        .controlSize(.large)
                        Spacer()
                        Button("批准执行") {
                            Task { await pm.approveTool(app.id) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
            }
            Spacer()
        }
        .padding(20)
        .background(AppPalette.canvas)
    }

    private var placeholderDetail: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 30))
                .foregroundStyle(AppPalette.muted)
            Text("选择左侧项目查看详情")
                .font(.system(size: 13))
                .foregroundStyle(AppPalette.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas)
    }

    private var emptyInboxView: some View {
        VStack(spacing: 12) {
            IconBadge(symbol: "checkmark.seal.fill", color: Color(red: 0.09, green: 0.64, blue: 0.29), size: 52, iconSize: 24)
            Text("暂无待审批项")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(AppPalette.ink)
            Text(pm.health.hermesReachable ? "所有拟稿与工具审批都已处理完毕。" : "Hermes-WX (:\(pm.config.hermesPort)) 尚未启动。")
                .font(.system(size: 12))
                .foregroundStyle(AppPalette.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas)
    }
}
