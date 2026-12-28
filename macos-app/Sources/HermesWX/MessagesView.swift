import SwiftUI

struct MessagesView: View {
    @Bindable var pm: ProcessManager
    @State private var filterKind = 0 // 0 全部, 1 私聊, 2 群聊
    @State private var searchText = ""
    @State private var selectedEventId: Int? = nil
    @State private var replyText = ""
    @State private var isSending = false
    @State private var showComposeSheet = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                PageHeader(
                    title: "消息与发送",
                    subtitle: "查看实时消息流，或选中会话直接发消息 / 拍一拍（共归档 \(pm.health.totalEventsCount) 条）"
                )
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppPalette.muted)
                    TextField("搜索...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(width: 170)
                .background(AppPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(AppPalette.border, lineWidth: 1)
                )

                Picker("", selection: $filterKind) {
                    Text("全部").tag(0)
                    Text("私聊").tag(1)
                    Text("群聊").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 165)

                Button {
                    Task { await pm.loadFriendsIfNeeded() }
                    showComposeSheet = true
                } label: {
                    Label("新建发信", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            if filteredEvents.isEmpty {
                emptyView
            } else {
                HSplitView {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(filteredEvents) { ev in
                                messageRow(ev)
                            }
                        }
                        .padding(12)
                    }
                    .frame(minWidth: 320, idealWidth: 420)
                    .background(AppPalette.canvas)

                    detailInspector
                        .frame(minWidth: 300, idealWidth: 350, maxWidth: 430)
                }
            }
        }
        .background(AppPalette.canvas)
        .sheet(isPresented: $showComposeSheet) {
            ComposeMessageSheet(pm: pm, isPresented: $showComposeSheet)
        }
        .onAppear {
            if selectedEventId == nil {
                selectedEventId = filteredEvents.first?.id
            }
        }
    }

    private var filteredEvents: [RecentMessageEvent] {
        pm.recentEvents.filter { ev in
            if filterKind == 1 && ev.isGroup { return false }
            if filterKind == 2 && !ev.isGroup { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return ev.displayChat.localizedCaseInsensitiveContains(q)
                || ev.displaySender.localizedCaseInsensitiveContains(q)
                || (ev.text ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    private func messageRow(_ ev: RecentMessageEvent) -> some View {
        let isSel = selectedEventId == ev.id
        return Button {
            selectedEventId = ev.id
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(ev.isMine ? Color.blue : Color(red: 0.09, green: 0.64, blue: 0.29))
                        .frame(width: 7, height: 7)
                    Text(ev.displayChat)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(AppPalette.ink)
                        .lineLimit(1)
                    if !ev.displaySender.isEmpty && ev.displaySender != ev.displayChat {
                        Text("· \(ev.displaySender)")
                            .font(.system(size: 11))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(ev.formattedTime)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(AppPalette.muted)
                }

                Text((ev.text ?? "").replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 12))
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

    @ViewBuilder
    private var detailInspector: some View {
        if let ev = filteredEvents.first(where: { $0.id == selectedEventId }) ?? filteredEvents.first {
            VStack(alignment: .leading, spacing: 14) {
                SurfaceCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(ev.displayChat)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(AppPalette.ink)
                            Spacer()
                            StatusPill(
                                text: ev.isMine ? "我发出" : "收到",
                                color: ev.isMine ? .blue : Color(red: 0.09, green: 0.64, blue: 0.29),
                                showDot: false
                            )
                        }

                        Text("发送者：\(ev.displaySender.isEmpty ? ev.displayChat : ev.displaySender)  ·  \(ev.formattedTime)")
                            .font(.system(size: 11))
                            .foregroundStyle(AppPalette.muted)

                        ScrollView {
                            Text(ev.text ?? "（空消息）")
                                .font(.system(size: 13))
                                .foregroundStyle(AppPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                        .frame(maxHeight: 200)
                        .background(AppPalette.subtleFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        HStack(spacing: 8) {
                            if let kind = ev.kind, !kind.isEmpty {
                                StatusPill(text: kind, color: .secondary, showDot: false)
                            }
                            if let action = ev.action, !action.isEmpty {
                                StatusPill(text: action, color: .purple, showDot: false)
                            }
                            Spacer()
                            Button("拍一拍") {
                                let target = (ev.sender ?? "").isEmpty ? ev.chat : (ev.sender ?? ev.chat)
                                Task {
                                    let res = await pm.callSendapi(
                                        method: "POST",
                                        path: "/api/pat",
                                        jsonBody: "{\"chat\":\"\(ev.chat)\",\"patted\":\"\(target)\"}"
                                    )
                                    pm.actionBanner = res.status < 400 ? "已拍一拍 \(ev.displaySender.isEmpty ? ev.displayChat : ev.displaySender)" : "拍一拍失败"
                                }
                            }
                            .controlSize(.small)
                            .disabled(!pm.health.sendapiReachable)
                        }
                    }
                }

                SurfaceCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionHeader(title: "回复此会话", subtitle: ev.displayChat)
                        TextEditor(text: $replyText)
                            .font(.system(size: 12.5))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(height: 84)
                            .background(AppPalette.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(AppPalette.border, lineWidth: 1)
                            )

                        HStack {
                            Button("设为草稿模式") {
                                Task {
                                    await pm.createOrUpdatePolicy(
                                        chat: ev.chat,
                                        chatName: ev.displayChat,
                                        mode: "draft",
                                        note: ""
                                    )
                                }
                            }
                            .controlSize(.small)

                            Spacer()

                            Button {
                                let msg = replyText
                                isSending = true
                                Task {
                                    let ok = await pm.sendWeChatText(chat: ev.chat, text: msg)
                                    isSending = false
                                    if ok { replyText = "" }
                                }
                            } label: {
                                Label("发送", systemImage: "paperplane.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isSending || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pm.health.sendapiReachable)
                        }
                    }
                }

                Spacer()
            }
            .padding(16)
            .background(AppPalette.canvas)
        } else {
            Spacer()
        }
    }

    private var emptyView: some View {
        VStack(spacing: 8) {
            IconBadge(symbol: "bubble.left.and.bubble.right", color: AppPalette.muted, size: 46, iconSize: 20)
            Text(pm.health.hermesReachable ? "暂无匹配的消息记录" : "Hermes-WX (:\(pm.config.hermesPort)) 未启动")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AppPalette.ink)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas)
    }
}

private struct ComposeMessageSheet: View {
    @Bindable var pm: ProcessManager
    @Binding var isPresented: Bool

    @State private var selectedContactId = ""
    @State private var targetChat = "filehelper"
    @State private var text = ""
    @State private var isSending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("发送微信消息")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(AppPalette.ink)

            if !pm.friends.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("选择联系人 / 群聊")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AppPalette.muted)
                    Picker("", selection: $selectedContactId) {
                        Text("手动输入 wxid / 群ID...").tag("")
                        ForEach(pm.friends) { f in
                            Text("\(f.displayName) (\(f.wxid))").tag(f.wxid)
                        }
                    }
                    .onChange(of: selectedContactId) { _, val in
                        if !val.isEmpty { targetChat = val }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("目标会话 ID")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                TextField("filehelper / wxid_...", text: $targetChat)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("消息内容")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                TextEditor(text: $text)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 110)
                    .background(AppPalette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(AppPalette.border, lineWidth: 1)
                    )
            }

            HStack {
                Button("取消") { isPresented = false }
                Spacer()
                Button("立即发送") {
                    isSending = true
                    Task {
                        let ok = await pm.sendWeChatText(chat: targetChat.trimmingCharacters(in: .whitespaces), text: text)
                        isSending = false
                        if ok { isPresented = false }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSending || targetChat.trimmingCharacters(in: .whitespaces).isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(AppPalette.canvas)
    }
}
