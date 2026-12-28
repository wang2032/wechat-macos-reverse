import SwiftUI

struct KnowledgeView: View {
    @Bindable var pm: ProcessManager
    @State private var subTab = 0 // 0 文档列表, 1 检索测试, 2 导入文本
    @State private var query = ""
    @State private var newTitle = ""
    @State private var newCollection = "default"
    @State private var newText = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(
                    title: "知识库",
                    subtitle: "管理 Hermes 本地 RAG 文档、测试切片召回或直接补充知识片段（共 \(pm.kbDocs.count) 篇）"
                )
                Spacer()
                Picker("", selection: $subTab) {
                    Text("已导入文档").tag(0)
                    Text("检索测试").tag(1)
                    Text("导入知识").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 270)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            if !pm.health.hermesReachable {
                VStack(spacing: 10) {
                    IconBadge(symbol: "books.vertical", color: AppPalette.muted, size: 46, iconSize: 20)
                    Text("Hermes-WX (:\(pm.config.hermesPort)) 未启动")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppPalette.ink)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch subTab {
                case 0: docsTab
                case 1: searchTab
                default: ingestTab
                }
            }
        }
        .background(AppPalette.canvas)
        .onAppear {
            Task { await pm.loadKBDocs() }
        }
    }

    private var docsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if pm.kbDocs.isEmpty {
                    SurfaceCard(padding: 36) {
                        HStack {
                            Spacer()
                            Text("暂无已导入的知识库文档")
                                .font(.system(size: 13))
                                .foregroundStyle(AppPalette.muted)
                            Spacer()
                        }
                    }
                } else {
                    ForEach(pm.kbDocs) { doc in
                        SurfaceCard(padding: 14) {
                            HStack(spacing: 12) {
                                IconBadge(symbol: "doc.text.fill", color: .purple, size: 34, iconSize: 15)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(doc.displayTitle)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(AppPalette.ink)
                                        if let col = doc.collection, !col.isEmpty {
                                            StatusPill(text: col, color: .purple, showDot: false)
                                        }
                                    }
                                    Text("\(doc.chunkCount ?? 0) 个切片 · \(doc.charCount ?? 0) 字符 · \(doc.source)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(AppPalette.muted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button {
                                    Task { await pm.deleteKBDoc(source: doc.source, collection: doc.collection ?? "") }
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(AppPalette.muted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var searchTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    TextField("输入要检索的问题或关键词...", text: $query)
                        .textFieldStyle(.roundedBorder)
                    Button("检索") {
                        Task { await pm.searchKB(query: query) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                ForEach(pm.kbHits) { hit in
                    SurfaceCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(hit.title ?? "命中片段")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(AppPalette.ink)
                                if let col = hit.collection {
                                    StatusPill(text: col, color: .blue, showDot: false)
                                }
                                Spacer()
                                if let score = hit.score {
                                    Text(String(format: "score %.2f", score))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(AppPalette.muted)
                                }
                            }
                            if let path = hit.headingPath, !path.isEmpty {
                                Text(path)
                                    .font(.system(size: 11))
                                    .foregroundStyle(AppPalette.muted)
                            }
                            Text(hit.content ?? "")
                                .font(.system(size: 12))
                                .foregroundStyle(AppPalette.ink)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(AppPalette.subtleFill)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var ingestTab: some View {
        ScrollView {
            SurfaceCard(padding: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeader(title: "录入内联知识片段")
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("标题")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppPalette.muted)
                            TextField("例如：请假与报销说明", text: $newTitle)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("分组 Collection")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppPalette.muted)
                            TextField("default", text: $newCollection)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 150)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("知识正文（支持 Markdown）")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppPalette.muted)
                        TextEditor(text: $newText)
                            .font(.system(size: 12.5))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 160)
                            .background(AppPalette.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(AppPalette.border, lineWidth: 1)
                            )
                    }

                    HStack {
                        Spacer()
                        Button("导入到知识库") {
                            let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            let title = t.isEmpty ? "inline-note" : t
                            Task {
                                await pm.ingestKBText(
                                    source: "\(title).md",
                                    title: title,
                                    collection: newCollection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : newCollection,
                                    text: newText
                                )
                                newTitle = ""
                                newText = ""
                                subTab = 0
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .padding(24)
        }
    }
}
