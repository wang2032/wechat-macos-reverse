import SwiftUI

struct SettingsView: View {
    @Bindable var pm: ProcessManager
    @State private var draftConfig: AppConfig = AppConfig.load()
    @State private var settingsSubTab = 0 // 0 常规行为, 1 路径与端口

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    PageHeader(
                        title: "偏好设置",
                        subtitle: "配置开机启动、通知行为及本地工程路径"
                    )
                    Spacer()
                    Picker("", selection: $settingsSubTab) {
                        Text("常规行为").tag(0)
                        Text("路径与端口").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 200)

                    Button("保存设置") {
                        pm.saveConfig(draftConfig)
                        pm.actionBanner = "设置已保存"
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draftConfig == pm.config)
                }

                if settingsSubTab == 0 {
                    SurfaceCard(padding: 18) {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionHeader(title: "启动与后台行为")
                            Toggle("开机自动启动 HermesWX", isOn: Binding(
                                get: { pm.launchAtLoginEnabled },
                                set: { pm.setLaunchAtLogin($0) }
                            ))
                            Divider().opacity(0.5)
                            Toggle("退出客户端时同时停止后台服务与微信", isOn: $draftConfig.stopServicesOnQuit)
                            Divider().opacity(0.5)
                            Toggle("登录后自动尝试刷新图片 AES 解密密钥", isOn: $draftConfig.autoRefreshKeysOnLogin)
                            Divider().opacity(0.5)
                            Toggle("有新待审批草稿或工具请求时发送系统通知", isOn: $draftConfig.enableNotifications)
                        }
                    }
                } else {
                    SurfaceCard(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "工程目录与二进制路径")
                            settingField("wechat-macos-reverse 仓库", text: $draftConfig.wxrRepoPath)
                            settingField("hermes-wx 仓库", text: $draftConfig.hermesRepoPath)
                            settingField("Python 3 可执行文件", text: $draftConfig.pythonBin)
                            settingField("官方微信路径", text: $draftConfig.originalWeChatApp)
                            settingField("注入副本路径", text: $draftConfig.copyWeChatApp)
                        }
                    }

                    SurfaceCard(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "本地服务端口")
                            HStack(spacing: 24) {
                                HStack {
                                    Text("SendAPI 端口")
                                        .font(.system(size: 12))
                                        .foregroundStyle(AppPalette.muted)
                                    TextField("", value: $draftConfig.sendapiPort, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 90)
                                }
                                HStack {
                                    Text("Hermes-WX 端口")
                                        .font(.system(size: 12))
                                        .foregroundStyle(AppPalette.muted)
                                    TextField("", value: $draftConfig.hermesPort, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 90)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(AppPalette.canvas)
        .onAppear {
            draftConfig = pm.config
        }
    }

    private func settingField(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(AppPalette.muted)
                .frame(width: 190, alignment: .leading)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
        }
    }
}
