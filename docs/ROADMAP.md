# 开发进度与路线图（Roadmap）

> 更新时间：2026-12-24 · 适用版本：macOS 微信 4.2.0 – 4.2.2（arm64）
>
> 本文汇总 `wechat-macos-reverse` 当前各模块的真实完成度、4.2.2 底层逆向成果，以及后续开发优先级。

---

## 一、总体进展概览

| 阶段 | 状态 | 核心成果 |
|---|---|---|
| **阶段 1：数据主权（只读离线）** | ✅ 已完成 | `wxhook.dylib` 抓主密钥、`wxq`/`wxdec` SQLCipher 解密查询、APFS 快照、`wxr` 全套 CLI / 导出 / HTML / AI 问答 / 日报 / 画像 / DSH & OpenClaw 集成 |
| **阶段 2：本地收发通道（HTTP/SSE + 发送侧）** | 🟡 主体完成，待真机闭环 | `wxr sendapi`（`:8779`）全功能上线；`wxagent.dylib` 已完成 Qt 槽路径（`slot`）与 **4.2.2 无 UI 内核直发（Route K：`CoSendTextMessage`）**，待注入运行态微信完成端到端实机验收 |
| **阶段 3：4.2.2 私有接口与多媒体解密** | 🔬 逆向完成，待工程化 | 已提取 127 个 Core Service Hub 服务、新版 `RedesignChatInputView`、`.dat` V2 图像解密完整算法及 `MultiMediaDyn` 解码入口，待封装为 `wxr` 命令与 API |
| **阶段 4：富媒体发送与更多社交操作** | 📋 规划中 | 图片/文件发送（`CoSendAttachsMessage`）、朋友圈同步、已读/撤回、进程内低延迟消息 hook 等 |

图例：✅ 稳定可用　🟡 代码已就绪，依赖运行态验证/本地配置　🔬 底层算法/偏移已逆向，待封装　❌ 暂未逆向/未规划

---

## 二、分模块进度清单

### 1. 密钥抓取与本地数据库

| 能力 | 状态 | 入口 / 依据 | 备注 |
|---|---|---|---|
| 运行态抓账号主密钥（`CCKeyDerivationPBKDF`） | ✅ | [`tools/wxhook_dylib.c`](../tools/wxhook_dylib.c) | 需一次重签副本登录 |
| 只读 SQLCipher 查询 / 整库解密 | ✅ | [`tools/wxq.c`](../tools/wxq.c)、[`tools/wxdec.c`](../tools/wxdec.c) | `SQLITE_OPEN_READONLY` + 仅允许 `SELECT` |
| APFS 快照与 zstd 解压 | ✅ | [`src/wxr/wx.py`](src/wxr/wx.py)、[`src/wxr/zstd.py`](src/wxr/zstd.py) | 毫秒级 `cp -c`，不碰运行中库 |
| `.factory` 异常目录复盘与抢救 | ✅ | [`docs/RECOVERY.md`](RECOVERY.md) | 文档与人工流程已整理 |

### 2. 数据查询、导出与上层应用

| 能力 | 状态 | 入口 / 依据 | 备注 |
|---|---|---|---|
| 会话 / 联系人 / 消息 / 全文检索 | ✅ | [`src/wxr/core.py`](../src/wxr/core.py)、[`src/wxr/cli.py`](../src/wxr/cli.py) | 支持备注/群名/`wxid` 归一与游标分页 |
| 单文件汇总库（`export/wechat.db`） | ✅ | `wxr export` | 含 `messages` / `chats` / `contacts` / `moments` 四张表 |
| 静态离线网页（聊天 + 本地朋友圈） | ✅ | `wxr html`（[`gen_moments.py`](../src/wxr/pipeline/gen_moments.py)） | 从本地 `sns/sns.db` 导出朋友圈，暂未暴露 HTTP API |
| 本地助手服务（浏览器 + AI 总结/建议） | ✅ | `wxr web`（`:8777`）、[`src/wxr/web/`](../src/wxr/web/) | 含自动回复框架（默认关闭、dry-run） |
| 检索问答 / 日报 / 监听 / 语言画像 / Skill | ✅ | `wxr ask` / `digest` / `watch` / `persona` / `skill` | 模型不可用时自动降级本地规则 |
| 外部集成（DSH / OpenClaw） | ✅ | [`plugins/dsh/`](../plugins/dsh/)、[`integrations/openclaw/`](../integrations/openclaw/) | `make dist` 可打包 DSH 插件 |

### 3. 本地收发服务与发送侧（`sendapi` + `wxagent`）

| 能力 | 状态 | 入口 / 依据 | 备注 |
|---|---|---|---|
| HTTP/SSE 收发网关（`:8779`） | ✅ | [`src/wxr/sendapi.py`](../src/wxr/sendapi.py)、[`sendapi_ui.html`](../src/wxr/sendapi_ui.html) | 读接口需密钥，发接口走 agent；28 条冒烟测试全过 |
| SSE 实时消息推送（单会话 / 全局） | ✅ | `GET /api/events` | 本地 `SessionTable` 轮询，端到端延迟约 1.5–2.5s |
| **Route K：无 UI 内核直发文本** | 🟡 | [`tools/wxagent.mm`](../tools/wxagent.mm)（`via="core"`） | `resolve_core_chain` + `ServiceHub_FindExisting` 绕过 `zcoro` TLS 守卫直调 `CoSendTextMessage`；4.2.2 `wxprobe` 已 `[OK]`，**待注入真微信实测** |
| **Route A/B：Qt 槽与 AppKit 键盘兜底** | 🟡 | [`tools/wxagent.mm`](../tools/wxagent.mm)（`via="slot"` / `"key"`） | 已兼容 `mmui::ChatInputView` 与新版 `mmui::RedesignChatInputView`；`slot` 依赖当前已打开会话 |
| 影子虚表 Hook（抓包运行期元调用） | 🟡 | `wxr agent hook` / `capture` | 用于运行态标定与回归诊断 |
| 多路径 Socket 自发现 | 🟡 | [`src/wxr/agent.py`](../src/wxr/agent.py) | 支持容器 `tmp/wxagent.sock` 与系统 `TMPDIR` 自动探测（工作区待提交） |

### 4. 已逆向待封装的 4.2.2 底层接口（🔬）

详见 [`docs/PRIVATE_INTERFACES.md`](PRIVATE_INTERFACES.md)：

| 领域 | 已提取能力 / 入口 | 当前缺口 |
|---|---|---|
| **图片解密（`.dat` V2）** | 已还原 15B 头、`AccountContext` 1B XOR 密钥 + 16B AES-128-ECB 密钥（含 32B 掩码）及拼接规则 | 尚未做成 `wxr` 解密工具与服务接口 |
| **WxAM 动图 & 语音解码** | 已定位 `MultiMediaDyn.framework` 的 `_wxam_dec_wxam2pic_5` 与 `_VoiceOpus_Decode` | 尚未编写 ctypes/CLI 包装 |
| **非 UI 附件/卡片发送** | 已定位 `CoSendAttachsMessage`（`0x24cb4c4`）、`CoSendInteractiveCardAction` | 需构造附件向量参数并接入 `wxagent.mm` |
| **主动拉取 / 同步协程** | 已定位 `CoGetAllMessageSessionList`、`CoGetContactListByCgi`、`CoQueryMessageBySvrId`、`CoDoSync`、`Timeline / SNS` 服务 | 尚未封装为按需同步接口 |
| **会话管理 Qt 槽** | `MarkSessionRead`、`TopSession`、`Hide`、`Delete`、`OnSelectedSession` | 仅静态定位，实例定位与调用未接出 |

### 5. 尚未覆盖的能力（❌）

- **朋友圈写入与互动**：发朋友圈、点赞、评论（目前仅支持从本地 `sns.db` 导出只读浏览）
- **好友与群管理**：加好友、通过好友验证、删好友、拉群/踢人/改群名
- **其他互动**：消息撤回封装、拍一拍、转账/红包、视频号
- **跨平台**：Windows / Linux / 移动端

---

## 三、开发方向与优先级路线图

### P0 · 近期闭环（稳定可用优先）

1. **完成 Route K（`CoSendTextMessage`）真机注入验收**
   - 在注入 `build/wxagent.dylib` 的微信 4.2.2 进程上验证 `wxr agent resolve`（`core_live: true`）与 `wxr send --chat 文件传输助手 --text "..."`；
   - 确认任意会话无需提前打开窗口即可直发，且 `POST /api/send` 返回 `receipt: true`；
   - 将 [`agent.py`](../src/wxr/agent.py) 的多路径 socket 探测与最新 `wxagent.mm` 的 `ServiceHub_FindExisting` 修复整理提交。
2. **版本自愈与回归门槛**
   - 消除 `wxagent.mm` 中 `find_class_known` 对 4.2.0 硬编码偏移的依赖（全面优先走 `resolve_send_chain` / `resolve_core_chain` 动态特征定位）；
   - 固化 `make probe` + `make test` 作为每次微信小版本升级后的首检命令。

### P1 · 高价值能力补齐（多媒体 + 富媒体发送）

1. **落地 `.dat` V2 图片与语音解密管线**
   - 实现独立解密器（支持离线提供 XOR/AES 密钥或进程内直接调用 `dat_get_xor_key` / `dat_get_aes_key`）；
   - 调用 `MultiMediaDyn.framework` 的 `wxam_dec_wxam2pic_5` 与 `VoiceOpus_Decode`，输出标准 PNG/JPEG/WAV；
   - 接入 `wxr export` / `wxr web` / `sendapi`（如 `GET /api/media`），让聊天导出和网页真正可看图、听语音。
2. **扩展发送侧支持图片与文件**
   - 基于 `CoSendAttachsMessage` 补齐 `POST /api/send` 的文件/图片发送能力（或 `type: text | image | file`）。

### P2 · 接口深化与低延迟事件流

1. **进程内新消息 / 发送回执 Hook**
   - 在 `StartSendMessageSyncStage` / `GetAddSendMessageToDb` 或新消息落库点打点，通过 `wxagent.sock` 主动推送事件，将 `sendapi` SSE 延迟从 `1.5–2.5s`（轮询）压低到 `<100ms`。
2. **高频辅助接口封装**
   - 暴露 `GET /api/moments`（读取/刷新本地与远端朋友圈）；
   - 增加标已读（`MarkSessionRead`）、按 `msgsvrid` 查询与消息撤回封装。

### P3 · 长期探索（按需推进）

- **轻量桌面化 / MCP 化**：将 `sendapi` 的读/发/搜索能力封装为标准 MCP Server，方便直接接入各类 AI 编程或个人助手；
- **非目标边界（长期保持）**：不做协议层 mmtls 伪造、不做批量群发/营销自动化、不绕过服务端风控，所有能力仅服务于**本人设备与本人账号的数据主权及个人工作流**。
