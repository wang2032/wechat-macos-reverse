import SwiftUI

struct InsightsView: View {
    @Bindable var pm: ProcessManager
    @State private var tab = 0 // 0 心情动态, 1 执行轨迹

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(
                    title: "心情与轨迹",
                    subtitle: "查看联系人情绪脉搏分析与 Hermes Agent 推理执行链路"
                )
                Spacer()
                Picker("", selection: $tab) {
                    Text("心情动态").tag(0)
                    Text("执行轨迹").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)

                Button {
                    pm.webReloadToken = UUID()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(AppPalette.canvas)

            Divider().opacity(0.5)

            if pm.health.hermesReachable, let url = URL(string: pm.config.hermesBaseURL) {
                WebViewContainer(
                    url: url,
                    reloadToken: pm.webReloadToken,
                    hermesTab: tab == 0 ? "moods" : "runs",
                    hideWebTopbar: true
                )
            } else {
                VStack(spacing: 12) {
                    IconBadge(symbol: "sparkles.rectangle.stack", color: AppPalette.muted, size: 48, iconSize: 22)
                    Text("Hermes-WX (:\(pm.config.hermesPort)) 未启动")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppPalette.ink)
                    Button("一键启动全部服务") {
                        Task { await pm.startOrRestartAll() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pm.isBusy)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(AppPalette.canvas)
    }
}
