import SwiftUI

struct DiagnosticsHubView: View {
    @Bindable var pm: ProcessManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(
                    title: "系统诊断",
                    subtitle: "管理微信注入副本重签、macOS 隐私授权与三进程运行日志"
                )
                Spacer()
                Picker("", selection: $pm.diagnosticsTab) {
                    ForEach(DiagnosticsSubTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            switch pm.diagnosticsTab {
            case .copy:
                WeChatCopyView(pm: pm, embedded: true)
            case .permissions:
                PermissionsView(pm: pm, embedded: true)
            case .logs:
                LogsView(pm: pm, embedded: true)
            }
        }
        .background(AppPalette.canvas)
    }
}
