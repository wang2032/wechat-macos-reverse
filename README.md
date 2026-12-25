# wechat-macos-reverse

**把本机 macOS 微信 4.2 变成可查询、可导出、可收发、可编程调度的本地数据与协议服务。**

- **读侧**：纯本地只读（APFS `cp -c` 快照 + SQLCipher 解密，不改原库）；解密库与汇总库都在你自己的机器上。
- **写/协议侧**：通过进程内注入的 `wxagent.dylib` 对接本地 HTTP/SSE 服务 `wxr sendapi`（`:8779`），支持**免本地数据库密钥**直调文本发送、**`newsync` 实时收消息 + Webhook 推送**、好友/群管理、朋友圈、拍一拍、撤回、视频号/公众号等 20+ 私有 CGI 接口。

> 这是给自己账号做的数据与自动化工具，不是「微信客户端破解」教程。只处理**你自己的**设备与账号。

---

## 它能做什么

| 能力 | 状态 | 入口 |
|---|---|---|
| 抓账号主密钥（每账号一次） | ✅ | `make tools` + `wxhook.dylib` |
| 解密 `db_storage/*.db` | ✅ | `wxr export` |
| 按「谁 + 时间 + 谁说的」查记录并总结 | ✅ | `wxr ask` |
| 全量汇总成单文件 SQLite | ✅ | `wxr export`（含 `build`） |
| 可离线浏览的聊天网页 / 朋友圈页 | ✅ | `wxr html` |
| 本地 HTTP 服务 + 三栏界面 | ✅ | `wxr web` |
| 收发与协议服务（控制台 + HTTP/SSE/Webhook） | ✅ | `wxr sendapi`（:8779），含免密钥实时收消息，见 [`docs/API.md`](docs/API.md) |
| 某天「我参与过」的日报 | ✅ | `wxr digest` |
| 增量监听新消息 | ✅ | `wxr watch` |
| 语言画像（说话风格量化） | ✅ | `wxr persona` |
| 回复风格 skill（喂给模型） | ✅ | `wxr skill` |
| DSH 插件：左侧栏一页浏览 | ✅ | [`plugins/dsh`](plugins/dsh) |
| OpenClaw 工具 `wx_chat` / `wx_digest` | ✅ | [`integrations/openclaw`](integrations/openclaw) |
| 在微信里替人发文本消息 | ✅ | Route K 无 UI 直发（`CoSendTextMessage`）+ `newsendmsg` CGI + Qt 槽兜底，见 §发送侧 |
| 协议层好友 / 群管理 / 互动 | ✅ | `wxr sendapi`（免密钥）：`/api/friends`、加删友、建群/拉踢/公告、拍一拍、撤回 |
| 朋友圈读写与互动（SNS） | ✅ | `wxr sendapi`（免密钥）：发动态/点赞/评论/删评/拉流；`wxr html` 本地导出 |
| 视频号 / 公众号 / Raw-PB 透传 | ✅ | `wxr sendapi`：`/api/finder/call`、`/api/biz/appmsg`、`/api/rawcgi` |
| 解图片 / 语音 / 视频附件 | ✅ | `./wxr media` + `:8779 /api/media/*` + MCP `wx_decode_media`：`.dat` V1/V2/XOR + `WXGF` 转图、`SILK_V3`/`Opus` 转 `WAV`（含 `media_*.db`）、`hardlink.db` 定位 `.mp4`/文件 |
| 红包 / 转账（`mmpay-bin`） | ❌ | 仅静态记录路由边界，不实现支付绕过 |

功能细节与逐条用法：[`docs/FEATURES.md`](docs/FEATURES.md)、[`docs/USAGE.md`](docs/USAGE.md)。
完整 HTTP / SSE 接口文档（端点 / 参数 / curl 示例）：[`docs/API.md`](docs/API.md)。
开发进度与后续路线图：[`docs/ROADMAP.md`](docs/ROADMAP.md)。
4.2.2 闭源底层接口与 `.dat` V2 逆向报告：[`docs/PRIVATE_INTERFACES.md`](docs/PRIVATE_INTERFACES.md)。

---

## 安装与微信版本要求

### 1. 微信版本与安装包说明

| 项目 | 要求 / 说明 |
|---|---|
| **支持系统与架构** | **macOS Apple Silicon（`arm64` / `arm64e`）**；不支持 Intel (`x86_64`)、Windows 或 Linux |
| **微信客户端版本** | **WeChat for macOS `4.2.x`**（开发与实测基线：**`4.2.2` / build `270857`**；兼容 `4.2.0` 起步结构） |
| **不兼容版本** | `4.0.x` 及更早版本（无 `wechat.dylib` 协程/CGI 引擎，密钥与 DB 结构亦不同） |
| **关于微信安装包** | 官方 `.app` 约 `1.4 GB` 且属于闭源商业软件，受 GitHub 100 MB 单文件限制与版权边界约束，**本仓库不分发微信安装包/二进制文件** |

- **自检本机微信版本**：
  ```bash
  defaults read /Applications/WeChat.app/Contents/Info.plist CFBundleShortVersionString
  defaults read /Applications/WeChat.app/Contents/Info.plist CFBundleVersion
  ```
- **建议做法**：
  1. 若当前 `/Applications/WeChat.app` 为 `4.2.2`，建议先自行备份一份官方安装包（`.dmg`）或打包留存 `/Applications/WeChat.app`，并在微信设置中**关闭自动更新**，避免客户端悄悄升级破坏特征。
  2. 若微信已升级到新 `4.2.x` 小版本，可先执行 `./build/wxprobe /Applications/WeChat.app/Contents/Resources/wechat.dylib` 静态校验，再重新 `make agent-install` 同步副本。

### 2. 编译与安装项目

```bash
git clone https://github.com/wang2032/wechat-macos-reverse.git
cd wechat-macos-reverse

make tools                 # 编译 wxq / wxdec / wxsql / wxhook.dylib / wxagent.dylib 到 build/
make probe                 # 静态自校验 4.2.x Qt 链、Route K 与 Raw-PB CGI 引擎
./wxr --help               # 免安装启动器（等价 PYTHONPATH=src python3 -m wxr.cli）

# 可选：装成全局命令
python3 -m pip install -e .
```

> 没装成功也不影响用：`./wxr` 是个 sh 包装，只依赖 Python 3 标准库。

编译需要 `brew install sqlcipher openssl@3`（只在编译期用；`wxq`/`wxdec` 静态链接，产物可单独拷走）。
运行时只需要 Python 3 标准库 + macOS 自带的 `libzstd`。

---

## 启动方式与端口一览

### 方式一：免密钥模式（只需发消息 / 实时收消息 / 协议接口）

不需要抓数据库主密钥，4 步直接起服务：

```bash
# 1. 编译并静态校验 agent（仅需一次，或微信升级后重跑）
make agent && make probe

# 2. 复制并重签副本到 ~/Applications/WeChat-wxr.app（不改官方原版）
make agent-install

# 3. 先 ⌘Q 完全退出官方微信，再带 wxagent.dylib 启动副本并扫码登录
make agent-run

# 4. 启动本地 HTTP / SSE / Webhook 服务（默认 127.0.0.1:8779）
./wxr sendapi --host 127.0.0.1 --port 8779
# 如需把实时消息推到你自己的 Webhook 服务（可选）：
# ./wxr sendapi --host 127.0.0.1 --port 8779 --webhook "http://127.0.0.1:9000/wechat-hook" --webhook-secret "123456"
```

验证是否就绪：`curl -s http://127.0.0.1:8779/api/resolve`（`core_ok` / `cgi_ok` / `newsync_hook_ok` 均为 `true`），实时看消息可直接连 SSE：`curl -N "http://127.0.0.1:8779/api/events?mode=sync"`。

### 方式二：全量模式（额外支持历史聊天读取 / 搜索 / 导出 / Web / 日报）

按下方「三步上手」抓到账号 32 字节主密钥并执行 `./wxr init` 后，即可同时使用历史数据库能力与其余服务。

### 服务与端口一览（双项目解耦，互不影响）

`wxr sendapi`（`8779`）与 `wxr web`（`8777`）已在代码层完全解耦（共享语义层 `core`，互不依赖），可独立启动、各自演进前端 UI 与客户端：

| 端口 / 端点 | 启动命令 | 用途说明 | 独立端口 / UI / 联调配置 |
|---|---|---|---|
| **`127.0.0.1:8779`** | `./wxr sendapi`（或 `make serve-send`） | **项目 A · 收发与协议服务**：标准模块化控制台 `sendapi_ui/`（Scalar + Hoppscotch 三栏 API 工作台 + 实时流 + Webhook）、发消息、好友/群/朋友圈/RawCGI | `--port` / `WXR_SENDAPI_PORT` / `SEND_PORT=`；`--ui` / `WXR_SENDAPI_UI`；`--cors` / `WXR_CORS=1` |
| **`127.0.0.1:8777`** | `./wxr web`（或 `make serve-web`） | **项目 B · 历史助手 Web 服务**：三栏界面 `web/ui.html`、历史浏览、全文搜索、AI 总结与回复建议（需 `wxr init`） | `--port` / `WXR_WEB_PORT` / `WEB_PORT=`；`--ui` / `WXR_WEB_UI`（自带 CORS） |
| **`127.0.0.1:8778`** | DSH 插件加载后自动拉起 | **DeepSeek Harness 插件本地服务**：供左侧栏「微信记录」页面调用 | 环境变量 `WX_BROWSER_PORT` |
| **`127.0.0.1:8765`** | `./wxr serve` | **离线导出浏览与搜索服务**：托管 `wxr html` 生成的 `export/` 静态页 | `./wxr serve <端口>` |
| **`127.0.0.1:8780` / `stdio`** | `./wxr mcp`（或 `make serve-mcp`） | **WeChat MCP Server**：完全解耦的 MCP JSON-RPC 桥接（透传 `:8779`，支持权限档位与会话白名单） | `--profile readonly\|assistant\|full`；`--allow-chats`；`--http --port 8780` |
| **自定义（如 `:9000`）** | 你自己的接收端服务 | **Webhook 接收端示例地址**：配合 `--webhook http://127.0.0.1:9000/wechat-hook` 使用，仓库不内置监听 `9000` | `--webhook` 参数 |
| **Unix Domain Socket** | `make agent-run` 后创建 | `wxagent.sock`（位于微信容器 `tmp/wxagent.sock` 或 `$TMPDIR/wxagent.sock`），`wxagent.dylib` 进程内通信入口 | `WXR_AGENT_SOCK` 环境变量 |

> 开发独立前端/客户端时（如 Vite/React/Electron 跑在 `:5173` 或 `:3000`），可用 `./wxr sendapi --port 8779 --cors` 直接跨域联调 `8779`，或同时另开终端跑 `./wxr web --port 8777`，两个端口与模块互不干扰。

---

## 三步上手（全量历史库模式）

### 1. 拿密钥

```bash
cp -cR /Applications/WeChat.app ./WeChatHook.app
# entitlements = 原版 + disable-library-validation + allow-dyld-environment-variables
codesign -f -s - --entitlements docs/entitlements.wx.plist ./WeChatHook.app/Contents/MacOS/WeChat

DYLD_INSERT_LIBRARIES=$PWD/build/wxhook.dylib ./WeChatHook.app/Contents/MacOS/WeChat
```

登录目标账号，日志里 `rounds=256000` 那条的 `pw` 就是主密钥：

```
PBKDF2 alg=2 pwlen=32 saltlen=16 prf=5 rounds=256000 pw=<64 位 hex> salt=<32 位 hex>
```

细节与失败情形见 [`docs/USAGE.md`](docs/USAGE.md) 第一节（含 `-arch arm64e`、SIP、ad-hoc 重签的坑）。

### 2. 写配置

```bash
wxr init --account wxid_example_0001 --key <64 位 hex>   # 写 ~/.config/wxr/config.json (0600)
wxr status                                               # 体检：账号/密钥/工具/汇总库
```

密钥也可以只放环境变量 `WXR_DB_KEY`，不落盘。

### 3. 用

```bash
wxr chats                                   # 会话列表（按最后消息时间）
wxr messages --chat 老婆 --limit 30         # 最近 30 条
wxr ask --who 羽毛球 --yesterday --ask "最后定了几点"
wxr search -q 分镜 --limit 20               # 全局搜索
wxr digest --date 2026-11-19                # 当天我参与过的会话日报
wxr export                                  # 全量导出 + 汇总库 export/wechat.db
wxr html                                    # 静态页面 export/index.html
wxr persona --viz                           # 语言画像 + 可视化页
wxr web                                     # 本地界面 http://127.0.0.1:8777
wxr sendapi                                 # 收发与协议服务 http://127.0.0.1:8779（支持 --webhook 免 DB 密钥实时推送）
```

---

## 工作原理

```
db_storage/*.db (SQLCipher)
   │  cp -c 克隆（毫秒级，不动原文件）
   ▼
 /tmp 下的副本
   │  wxq <db> <key> "select …"（READONLY + 只允许 SELECT）
   ▼
 TSV → zstd 解压 → XML 抽文本 → Name2Id 映射发送者
   │
   ├─ wxr ask / digest / watch     查询与日报
   ├─ export/wechat.db             汇总库（四张表）
   └─ web / DSH 插件 / 静态页面     界面
```

微信在运行时用 `sqlite3_key(db, key, 32)` 把 **32 字节账号级主密钥**交给 SQLCipher：同账号所有库共用一把 key，每个库各有自己的 16 字节 salt；key 不落盘，也不以 `x'<key><salt>'` 字符串形式存在（4.0.x 才是那样）。
所以正确做法是从 `CCKeyDerivationPBKDF` 的入参里截获它。原理与参数在 [`docs/REVERSE_ENGINEERING.md`](docs/REVERSE_ENGINEERING.md)。

---

## 项目结构

```
src/wxr/            Python 包（config / wx / core / llm / 各能力模块 / web / pipeline）
tools/              C/ObjC++ 工具：wxq（只读查询）、wxdec（解密）、wxhook（抓钥）、wxagent（发送 agent）
plugins/dsh/        DeepSeek Harness 插件：侧栏「微信记录」整页 + 本地 8778 服务
integrations/openclaw/  OpenClaw 工具：wx_chat、wx_digest
tests/              冒烟测试（不需要微信、不需要密钥）
docs/               API / ROADMAP / PRIVATE_INTERFACES / ARCHITECTURE / FEATURES / USAGE / BUILD / REVERSE_ENGINEERING / SEND_* / RECOVERY
```

分层与扩展方式见 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)：
**基础层（wx）→ 语义层（core）→ 能力层 → 入口层（CLI / 页面 / 插件）**，依赖单向。
加一个新命令 = 写一个模块 + 在 `cli.py` 注册 + 一条测试。

---

## 发送侧与底层 CGI 引擎（Route K + `SendCgiCore`）

微信 4.2 的前端是静态链接的 Qt（`mmui::ChatInputView` / 新版 `mmui::RedesignChatInputView`），但底层业务实际跑在 C++20 协程服务（`AccountContext → ServiceHub → SendMsgService`）与非协程 Protobuf CGI 分发引擎（`CgiClient::SendCgiCore`）上。[`tools/wxagent.mm`](tools/wxagent.mm) → `build/wxagent.dylib` 实现了双引擎接入：

1. **主路径（`via="core"`，默认，Route K → CGI 兜底）**：通过 `ServiceHub_FindExisting` + `GetService_create` 校验登录后，在主线程直调 `CoSendTextMessage`（不依赖打开会话窗口、不碰 UI）；失败时自动回落 `newsendmsg` CGI（也支持显式 `via="cgi"`）。
2. **UI 兜底路径（`via="slot"` / `via="key"`）**：保留 Qt 元数据槽（`setPlainText` + `qt_static_metacall(Send)`）与 AppKit 合成键路径。
3. **非协程 Raw-PB CGI 引擎与免密钥实时收包**：自建 `CgiTaskBase` 虚表桥接底层网络层，**无需本地 SQLite 密钥**即可调用 `/api/friends`、`/api/contacts/*`、`/api/chatrooms/*`、`/api/sns/*`、`/api/pat`、`/api/revoke`、`/api/finder/call`、`/api/biz/appmsg` 及 `/api/rawcgi`；同时通过 `CgiClient::vt[5]` + `newsync::Buf2Resp` 虚表拦截实现免密钥 SSE 与 `--webhook` / `/api/webhook` 实时推送。

```bash
make agent && make probe          # 静态自校验（Qt 链 + Route K + CgiEngine，不需要注入）
make agent-install                # 复制 + 重签 ~/Applications/WeChat-wxr.app
make agent-run                    # 先 ⌘Q 退出微信，再带 dylib 启动副本
wxr agent resolve                 # 实机验证 core_live=true / cgi_ok=true
wxr send --chat 文件传输助手 --text "wxr selftest"
```

细节：[`docs/API.md`](docs/API.md)（全量 HTTP/SSE 接口与示例）、[`docs/PRIVATE_INTERFACES.md`](docs/PRIVATE_INTERFACES.md)（4.2.2 内核与 CGI 逆向报告）、[`docs/SEND_ANALYSIS.md`](docs/SEND_ANALYSIS.md)、[`docs/SEND_DESIGN.md`](docs/SEND_DESIGN.md)。

边界：重签副本会换掉签名，微信钥匙串条目可能失效（需重新扫码）；实时收消息（SSE `mode=sync` / Webhook）已走 `newsync` 免密钥拦截，仅读取历史库与 SSE `mode=db` 回退需要 `wxr init` 配好主密钥。

---

## 常见坑

**`file is not a database (26)`** —— key 或用法不对。必须是 `sqlite3_key(db, <32 字节二进制>, 32)`，`PRAGMA key="x'…'"` 和 `PRAGMA key='<hex 文本>'` 都是错的（CLI 表达不了二进制口令）。

**每个账号一把 key** —— 小号 key 解不开大号库。

**`unsupported file format` / 打不开** —— 先 `cp -c` 克隆再查，别对正在写的库直接跑。

**`.factory` 目录** —— 微信偶尔会把库挪到 `message_0.db.factory/<时间戳>/` 并用新 salt 重新加密，那份档案用原 key 打不开。出事第一件事：**停掉微信，把 `.factory` 和你的克隆都拷出来**。复盘见 [`docs/RECOVERY.md`](docs/RECOVERY.md)。

**卡片消息变 `[卡片消息]`** —— 应用消息正文是 XML，抽取失败时会退化为标签；`wxr export` 里用正则而不是 `ElementTree`（macOS 自带的 Python 可能缺 `expat`）。

---

## 安全与边界

- 仓库里**没有**任何真实密钥、wxid、聊天内容；示例统一 `wxid_example_0001` / `<KEY>`。
- 主密钥等价于你账号聊天数据的钥匙：别提交、别外发、别放进截图。
- 只用在自己账号、自己设备上；解密他人的库在多数司法辖区是违法的。
- 微信更新可能改变加密参数或库结构——升级后先跑 `wxr status` 和一条 `wxr chats` 验证。

---

## 参考

- [`ydotdog/wechat-export-macos`](https://github.com/ydotdog/wechat-export-macos)：4.0.x 的 `x'<key><salt>'` 扫描与 SQLCipher 参数，本项目的起点（4.2 上已失效）。
- SQLCipher 4 的页格式与 HMAC 计算。
- 微信 4.2 的 UI 栈是静态链接的 Qt（`mmui::*`），底层业务与网络走 C++20 协程服务与 `CgiClient::SendCgiCore` —— 发送与协议操作优先走进程内无 UI 内核直调，不再依赖模拟按键或事件投递。

---

## 交流、合作与赞赏

如果这个项目对你有帮助，欢迎加群交流折腾经验、反馈问题，或请作者喝杯咖啡 ☕

- **QQ 交流群**：`947986727`（码农乌托邦）
- **商务 / 技术合作**：QQ `3114306330`（**添加好友请务必备注来意**）

<table>
  <tr>
    <td align="center" valign="middle" width="260">
      <img src="docs/assets/qq-group.jpg" height="280" alt="QQ 交流群：码农乌托邦（947986727）" />
    </td>
    <td align="center" valign="middle" width="260">
      <img src="docs/assets/qq-author.jpg" height="280" alt="作者 QQ：3114306330（添加请备注来意）" />
    </td>
    <td align="center" valign="middle" width="260">
      <img src="docs/assets/sponsor-wechat.png" width="240" alt="微信赞赏码（达不溜）" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub><b>QQ 群：码农乌托邦（947986727）</b></sub></td>
    <td align="center"><sub><b>合作联系：QQ 3114306330（请备注来意）</b></sub></td>
    <td align="center"><sub><b>微信赞赏（达不溜）</b></sub></td>
  </tr>
</table>

---

## 免责声明与法律条款

1. **合法与个人研究用途**：本项目所有代码、逆向分析文档与工具仅用于个人数据备份与技术研究学习，**严禁**用于任何违反所在地法律法规、侵犯他人合法权益或用于黑灰产、垃圾营销、未授权信息采集等非正当用途。
2. **仅限本人账号与设备**：使用者须保证仅在**本人合法拥有**的设备及本人账号上使用本项目。任何未经授权对他人设备、账号或聊天数据库进行的解密、读取、导出与传播行为，均由行为人自行承担全部法律责任。
3. **风控与数据风险提示**：进程注入（`DYLD_INSERT_LIBRARIES`）、客户端重签名及调用非官方私有协议**存在触发账号风控（如强制下线、功能受限甚至封号）及数据异常的风险**；使用前请务必做好数据备份，并自行评估相关风险。
4. **责任豁免（AS-IS）**：本项目按「现状」提供，不作任何明示或暗示的担保。因下载、编译、运行、修改或二次分发本项目所引起的任何直接或间接损失、账号异常、数据损毁或法律纠纷，**均由使用者本人自行承担**，项目作者及贡献者不承担任何责任。
5. **权利声明与下架联系**：本仓库不包含任何微信客户端原始二进制文件或官方闭源受保护资源。若任何相关权利方认为本项目内容存在不妥之处，请通过上述联系方式联系作者并说明情况，核实后将第一时间配合修改或删除。

---

MIT License，见 [`LICENSE`](LICENSE)。
