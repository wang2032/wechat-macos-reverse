import AppKit
import SwiftUI

struct LogsView: View {
    @Bindable var pm: ProcessManager
    var embedded: Bool = false
    @State private var selectedSource = 0
    @State private var filterText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if !embedded {
                    PageHeader(
                        title: "运行日志",
                        subtitle: "实时查看微信注入层、SendAPI (:\(pm.config.sendapiPort)) 与 Hermes-WX (:\(pm.config.hermesPort)) 日志"
                    )
                } else {
                    SectionHeader(title: "三进程实时日志", subtitle: "/tmp/wechat-wxr.log · /tmp/wxr-sendapi.log · /tmp/hermes-wx.log")
                }
                Spacer()
                Picker("", selection: $selectedSource) {
                    Text("WeChat-wxr").tag(0)
                    Text("SendAPI :\(pm.config.sendapiPort)").tag(1)
                    Text("Hermes-WX :\(pm.config.hermesPort)").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 340)
            }

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppPalette.muted)
                    TextField("过滤日志关键词...", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(AppPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(AppPalette.border, lineWidth: 1)
                )

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(filteredLines.joined(separator: "\n"), forType: .string)
                    pm.actionBanner = "已复制当前日志到剪贴板"
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }

                Button {
                    Task { await pm.refreshAll(includeLogs: true) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }

            SurfaceCard(padding: 0, cornerRadius: 12) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if filteredLines.isEmpty {
                            Text("（无匹配日志内容）")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(AppPalette.muted)
                                .padding(16)
                        } else {
                            ForEach(Array(filteredLines.enumerated()), id: \.offset) { idx, line in
                                HStack(alignment: .top, spacing: 10) {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(AppPalette.muted.opacity(0.65))
                                        .frame(width: 30, alignment: .trailing)
                                    Text(line)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(colorForLogLine(line))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.vertical, 1)
                            }
                        }
                    }
                    .padding(14)
                }
                .background(AppPalette.card)
            }
        }
        .padding(24)
        .background(AppPalette.canvas)
        .onAppear {
            Task { await pm.refreshAll(includeLogs: true) }
        }
    }

    private var rawLogText: String {
        switch selectedSource {
        case 0: return pm.wechatLogTail
        case 1: return pm.sendapiLogTail
        default: return pm.hermesLogTail
        }
    }

    private var filteredLines: [String] {
        let lines = rawLogText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return lines }
        return lines.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    private func colorForLogLine(_ line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("fail") || lower.contains("traceback") || lower.contains("exception") {
            return Color(red: 0.80, green: 0.14, blue: 0.14)
        }
        if lower.contains("warn") || lower.contains("timeout") {
            return Color(red: 0.78, green: 0.42, blue: 0.02)
        }
        if lower.contains("[ ok ]") || lower.contains(" 200 ") || lower.contains("ready") || lower.contains("hooked") {
            return Color(red: 0.07, green: 0.52, blue: 0.24)
        }
        return AppPalette.ink
    }
}
