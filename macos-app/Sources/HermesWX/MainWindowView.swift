import AppKit
import SwiftUI

struct MainWindowView: View {
    @Bindable var pm: ProcessManager
    @State private var expandedSections: Set<SidebarSection> = [.daily, .assistant, .engine]

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 196, ideal: 214, max: 250)
        } detail: {
            VStack(spacing: 0) {
                if pm.isBusy || !pm.actionBanner.isEmpty {
                    bannerStrip
                    Divider().opacity(0.5)
                }
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AppPalette.canvas)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if pm.selectedSidebar != .overview {
                    Button {
                        Task { await pm.startOrRestartAll() }
                    } label: {
                        Label(pm.health.copyWeChatRunning ? "重启全链路" : "启动", systemImage: "arrow.clockwise")
                    }
                    .disabled(pm.isBusy)

                    Button {
                        pm.bringWeChatToFront()
                    } label: {
                        Label("前置微信", systemImage: "macwindow")
                    }
                    .disabled(!pm.health.copyWeChatRunning)
                }
            }
        }
        .frame(minWidth: 1020, minHeight: 680)
    }

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                IconBadge(symbol: "bolt.horizontal.icloud.fill", color: .accentColor, size: 32, iconSize: 15)
                VStack(alignment: .leading, spacing: 1) {
                    Text("HermesWX")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(AppPalette.ink)
                    Text(pm.health.selfWxid.isEmpty ? "macOS 微信助手" : pm.health.selfWxid)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(AppPalette.muted)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            List(selection: $pm.selectedSidebar) {
                ForEach(SidebarSection.allCases) { section in
                    DisclosureGroup(
                        isExpanded: Binding(
                            get: { expandedSections.contains(section) },
                            set: { open in
                                if open { expandedSections.insert(section) }
                                else { expandedSections.remove(section) }
                            }
                        )
                    ) {
                        ForEach(SidebarItem.items(in: section)) { item in
                            sidebarRow(item)
                                .tag(item)
                        }
                    } label: {
                        Text(section.rawValue)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(AppPalette.muted)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider().opacity(0.4)

            HStack(spacing: 8) {
                Circle()
                    .fill(pm.readiness.color)
                    .frame(width: 8, height: 8)
                Text(pm.readiness.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                Spacer()
                if pm.health.sendapiReachable {
                    Text("seq \(pm.health.seq)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AppPalette.muted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func sidebarRow(_ item: SidebarItem) -> some View {
        HStack {
            Label(item.title, systemImage: item.icon)
                .font(.system(size: 12.5))
            Spacer()
            if item == .inbox && pm.pendingCount > 0 {
                Text("\(pm.pendingCount)")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18))
                    .foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.02))
                    .clipShape(Capsule())
            } else if item == .diagnostics && (pm.health.versionMismatch || pm.health.dylibNewerThanWeChatProcess) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
            }
        }
    }

    private var bannerStrip: some View {
        HStack(spacing: 10) {
            if pm.isBusy {
                ProgressView()
                    .controlSize(.small)
                Text(pm.busyMessage.isEmpty ? "正在处理..." : pm.busyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(AppPalette.ink)
            } else {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text(pm.actionBanner)
                    .font(.system(size: 12))
                    .foregroundStyle(AppPalette.ink)
            }
            Spacer()
            if !pm.isBusy {
                Button("关闭") {
                    pm.actionBanner = ""
                }
                .font(.system(size: 11))
                .buttonStyle(.plain)
                .foregroundStyle(AppPalette.muted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }

    @ViewBuilder
    private var detailContent: some View {
        switch pm.selectedSidebar ?? .overview {
        case .overview:
            OverviewView(pm: pm)
        case .inbox:
            InboxView(pm: pm)
        case .messages:
            MessagesView(pm: pm)
        case .policies:
            PoliciesView(pm: pm)
        case .knowledge:
            KnowledgeView(pm: pm)
        case .insights:
            InsightsView(pm: pm)
        case .sendapi:
            SendAPIConsoleView(pm: pm)
        case .diagnostics:
            DiagnosticsHubView(pm: pm)
        case .settings:
            SettingsView(pm: pm)
        }
    }
}
