# 开发进度与路线图（Roadmap）

> 更新时间：2026-12-24 · 适用版本：macOS 微信 4.2.0 – 4.2.2（arm64）
>
> 本文汇总 `wechat-macos-reverse` 当前各模块的真实完成度、4.2.2 底层逆向成果，以及后续开发优先级。

---

## 一、总体进展概览

| 阶段 | 状态 | 核心成果 |
|---|---|---|
| **阶段 1：数据主权（只读离线）** | ✅ 已完成 | `wxhook.dylib` 抓主密钥、`wxq`/`wxdec` SQLCipher 解密查询、APFS 快照、`wxr` 全套 CLI / 导出 / HTML / AI 问答 / 日报 / 画像 / DSH & OpenClaw 集成 |
| **阶段 2：本地收发通道（HTTP/SSE + 发送侧）** | ✅ 实机已通 | `wxr sendapi`（`:8779`）上线；`wxagent.dylib` 已完成 Route K（`CoSendTextMessage`）与 Qt 槽兜底，4.2.2 `build 270857` 实机注入 `core_live=true` |
| **阶段 3：4.2.2 非协程 Raw-PB CGI 引擎与扩展接口** | ✅ 主体完成 | 落地 `SendCgiCore` + `RawPbCgiTask` 虚表桥接，免密钥打通 `/api/friends`、加删好友、群管理 8 接口、朋友圈 7 接口、拍一拍、撤回、视频号/公众号及 `/api/rawcgi` |
| **阶段 4：免密钥实时推送与多媒体解密** | ✅ 核心完成 | **已完成 `newsync` 进程内拦截 + Webhook + `:8779` 多媒体解密转码（`.dat` V1/V2/XOR + `MultiMediaDyn` WXGF/Opus）**；图片/文件上传发送待补全 |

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

### 3. 本地收发服务、发送侧与 Raw-PB CGI 引擎（`sendapi` + `wxagent`）

完整接口清单见 [`docs/API.md`](API.md)。

| 能力 | 状态 | 入口 / 依据 | 备注 |
|---|---|---|---|
| HTTP/SSE 收发网关（`:8779`） | ✅ | [`src/wxr/sendapi.py`](../src/wxr/sendapi.py)、[`sendapi_ui.html`](../src/wxr/sendapi_ui.html) | 29 条冒烟测试全过；4.2.2 `270857` 实机 `core_live=true, cgi_ok=true` |
| SSE 实时收消息推流（免密钥 / DB 双模） | ✅ | `GET /api/events?mode=auto\|sync\|db` | `agent` 在线时自动走 `newsync` Hook 毫秒级推流（免 DB 密钥），不在线回落 DB 轮询 |
| **Webhook 实时推送（免密钥）** | ✅ | `--webhook` / `GET\|POST\|DELETE /api/webhook` | `CgiClient::vt[5]` + `newsync::Buf2Resp` 内存截获 `AddMsg`，支持多 URL 与 HMAC-SHA256 签名 |
| **Route K + CGI 文本直发** | ✅ | [`tools/wxagent.mm`](../tools/wxagent.mm)（`via="core"` / `"cgi"`） | `CoSendTextMessage` 主路径 + `newsendmsg` CGI 兜底，不依赖打开窗口 |
| **Route A/B：Qt 槽与键盘兜底** | ✅ | [`tools/wxagent.mm`](../tools/wxagent.mm)（`via="slot"` / `"key"`） | 兼容 `ChatInputView` 与 `RedesignChatInputView` |
| **免密钥协议拉好友 / 群** | ✅ | `GET/POST /api/friends` | `initcontact`（851）+ `batchgetcontactbriefinfo`（945），带 120s 缓存 |
| **互动 / 撤回 / 好友 / 群管理** | ✅ | `/api/pat`、`/api/revoke`、`/api/contacts/*`、`/api/oplog`、`/api/chatrooms/*` | 覆盖搜友、加友/通过、删友、建群、拉踢、审批、改群名、群公告、群详情 |
| **朋友圈（SNS）全套接口** | ✅ | `/api/sns/post`、`like`、`comment`、`op`、`timeline`、`userpage`、`detail` | 支持发布、赞/评、删评/删动态/私密、时间线/个人相册拉流 |
| **视频号 / 公众号 / 通用透传** | ✅ | `/api/finder/call`、`/api/biz/appmsg`、`/api/rawcgi` | 支持任意 URI 动态解析 `cmdid` 透传 Protobuf Wire |
| 多路径 Socket 自发现 | ✅ | [`src/wxr/agent.py`](../src/wxr/agent.py) | 自动探测容器 `tmp/wxagent.sock` 与系统 `TMPDIR` |

### 4. 已逆向待封装的 4.2.2 底层接口（🔬）

详见 [`docs/PRIVATE_INTERFACES.md`](PRIVATE_INTERFACES.md)：

| 领域 | 已提取能力 / 入口 | 当前缺口 |
|---|---|---|
| **图片解密（`.dat` V1/V2/XOR）** | ✅ 已完成 | 自愈解析 `dat_get_xor_key` / `dat_get_aes_key` + `CommonCrypto` AES-128-ECB + CLI `./wxr media` + `:8779` `/api/media/*` |
| **WxAM 动图 & 语音/视频附件** | ✅ 已完成 | 自愈解析 `MultiMediaDyn` 的 `wxam_dec_wxam2pic_5`、`SKP_Silk_SDK_Decode` (`#!SILK_V3`) 与 `VoiceOpus_Decode` 转 PNG/JPEG/GIF/WAV，并支持 `media_*.db` 语音与 `hardlink.db` 视频/文件定位 |
| **富媒体图片 / 附件发送** | 🔬 待封装 | 已定位 `CoSendAttachsMessage`、`uploadmsgimg`（`9`）、`sendappmsg`（`107`），需补齐 CDN 上传与附件向量构造 |
| **会话 UI 管理 Qt 槽** | `MarkSessionRead`、`TopSession`、`Hide`、`Delete`、`OnSelectedSession` | 仅静态定位，尚未接出业务端点 |

### 5. 边界与暂未实现（❌）

- **红包 / 转账（`mmpay-bin`）**：仅在 [`PRIVATE_INTERFACES.md`](PRIVATE_INTERFACES.md#73-转账与红包-cgi仅静态协议边界记录不实现自动支付绕过) 记录静态路由边界，**不实现**任何支付密码或资金划转逻辑
- **跨平台**：Windows / Linux / 移动端（当前仅面向 macOS arm64）

---

## 三、开发方向与优先级路线图

### P0 · 实机回归与稳定性加固

1. **逐接口实机回归清单**
   - 对 22 个 CGI 接口逐项完成真实微信 4.2.2 端到端回归与响应字段校验（含 `oplog`、`verifyuser`、`mmsnspost`、`batchrevokemsg` 等）；
   - 将 `make probe` + `make test` 固化为每次微信版本升级后的必跑基线。

### P1 · 多媒体解密与富媒体发送

1. **落地 `.dat` V2 图片与语音解密管线**
   - 实现独立解密器（支持离线提供 XOR/AES 密钥或进程内调用 `dat_get_xor_key` / `dat_get_aes_key`）；
   - 接入 `MultiMediaDyn.framework` 的 `wxam_dec_wxam2pic_5` 与 `VoiceOpus_Decode`，输出标准 PNG/JPEG/WAV，并在 `wxr export` / `wxr web` / `sendapi` 提供媒体访问。
2. **补齐图片 / 文件发送与朋友圈发图**
   - 接入 `uploadmsgimg` / `CoSendAttachsMessage` 与朋友圈图片 CDN 上传流程。

### P2 · 生态扩展与协议完善

1. **标准 MCP Server 封装**
   - 将 `sendapi` 的读/发/好友/群/朋友圈/实时流能力封装为标准 MCP 工具集，方便直接接入各类 AI 助手。
3. **长期边界**
   - 不做协议层 mmtls 伪造、不做批量群发/营销自动化、不涉足支付/资金接口，所有能力仅服务于**本人设备与本人账号的数据主权及个人工作流**。
