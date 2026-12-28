import SwiftUI

struct PoliciesView: View {
    @Bindable var pm: ProcessManager
    @State private var searchText = ""
    @State private var showAddSheet = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    PageHeader(
                        title: "会话策略",
                        subtitle: "管理每个联系人或群聊的自动回复模式（静默 / 草稿审批 / 自动回复）"
                    )
                    Spacer()
                    Button {
                        Task { await pm.refreshAll(includeLogs: false) }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }

                    Button {
                        Task { await pm.loadFriendsIfNeeded() }
                        showAddSheet = true
                    } label: {
                        Label("添加策略", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppPalette.muted)
                    TextField("搜索 chat / 备注名...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AppPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(AppPalette.border, lineWidth: 1)
                )

                if filteredPolicies.isEmpty {
                    SurfaceCard(padding: 36) {
                        HStack {
                            Spacer()
                            VStack(spacing: 8) {
                                IconBadge(symbol: "slider.horizontal.3", color: AppPalette.muted, size: 42, iconSize: 18)
                                Text(pm.health.hermesReachable ? "暂无自定义会话策略" : "Hermes-WX (:\(pm.config.hermesPort)) 未启动")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(AppPalette.ink)
                                Text("点击右上角“添加策略”可为任意好友或群聊配置独立回复模式")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppPalette.muted)
                            }
                            Spacer()
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(filteredPolicies) { policy in
                            policyRow(policy)
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(AppPalette.canvas)
        .sheet(isPresented: $showAddSheet) {
            AddPolicySheet(pm: pm, isPresented: $showAddSheet)
        }
    }

    private var filteredPolicies: [ChatPolicy] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return pm.policies }
        return pm.policies.filter {
            $0.chat.localizedCaseInsensitiveContains(q)
                || ($0.chatName ?? "").localizedCaseInsensitiveContains(q)
                || ($0.note ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    private func policyRow(_ policy: ChatPolicy) -> some View {
        SurfaceCard(padding: 14) {
            HStack(spacing: 12) {
                IconBadge(
                    symbol: policy.isGroup ? "person.3.fill" : "person.fill",
                    color: policy.modeColor,
                    size: 34,
                    iconSize: 14
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(policy.displayName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AppPalette.ink)
                        if policy.displayName != policy.chat {
                            Text(policy.chat)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(AppPalette.muted)
                        }
                        if let prof = policy.profile, !prof.isEmpty {
                            StatusPill(text: prof, color: .secondary, showDot: false)
                        }
                    }
                    if let note = policy.note, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(AppPalette.muted)
                    }
                }

                Spacer()

                Picker("", selection: Binding(
                    get: { policy.mode },
                    set: { newMode in
                        Task { await pm.updatePolicyMode(chat: policy.chat, mode: newMode) }
                    }
                )) {
                    Text("静默").tag("ignore")
                    Text("草稿").tag("draft")
                    Text("自动").tag("auto")
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                Button {
                    Task { await pm.deletePolicy(chat: policy.chat) }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(AppPalette.muted)
                }
                .buttonStyle(.plain)
                .help("恢复默认策略")
            }
        }
    }
}

private struct AddPolicySheet: View {
    @Bindable var pm: ProcessManager
    @Binding var isPresented: Bool

    @State private var selectedContactId = ""
    @State private var customChat = ""
    @State private var customName = ""
    @State private var mode = "draft"
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加会话策略")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(AppPalette.ink)

            if !pm.friends.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("从联系人/群聊选择（可选）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AppPalette.muted)
                    Picker("", selection: $selectedContactId) {
                        Text("手动输入 wxid / 群ID...").tag("")
                        ForEach(pm.friends) { f in
                            Text("\(f.displayName) (\(f.wxid))").tag(f.wxid)
                        }
                    }
                    .onChange(of: selectedContactId) { _, newId in
                        if let f = pm.friends.first(where: { $0.wxid == newId }) {
                            customChat = f.wxid
                            customName = f.displayName
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("会话 ID (wxid 或 ...@chatroom)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                TextField("例如 filehelper 或 123456@chatroom", text: $customChat)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("显示名称（可选）")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                TextField("例如 文件传输助手 / 工作群", text: $customName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("回复模式")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                Picker("", selection: $mode) {
                    Text("静默归档 (ignore)").tag("ignore")
                    Text("草稿审批 (draft)").tag("draft")
                    Text("自动回复 (auto)").tag("auto")
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("备注（可选）")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                TextField("例如 重要客户，需谨慎审核", text: $note)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Button("取消") { isPresented = false }
                Spacer()
                Button("保存策略") {
                    let chat = customChat.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !chat.isEmpty else { return }
                    Task {
                        await pm.createOrUpdatePolicy(
                            chat: chat,
                            chatName: customName.trimmingCharacters(in: .whitespacesAndNewlines),
                            mode: mode,
                            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        isPresented = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(customChat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(AppPalette.canvas)
    }
}
