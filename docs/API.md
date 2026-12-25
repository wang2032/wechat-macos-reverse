# wxr 本地服务与底层接口完整开发手册（WeChat macOS 4.2.2）

> 本手册覆盖 `wxr sendapi` 提供的全部 **HTTP / SSE / Webhook 接口**、底层 `wxagent.dylib` 的 **Unix Domain Socket JSON-RPC 协议**，以及 **`wxr.agent` Python SDK**。
> - HTTP 服务实现：[src/wxr/sendapi.py](../src/wxr/sendapi.py)（纯 Python 标准库，零第三方依赖，默认 `http://127.0.0.1:8779`）
> - 进程内原生引擎：[tools/wxagent.mm](../tools/wxagent.mm)（Mach-O 运行期自愈偏移、`SendCgiCore` Raw-PB 调度、`NewSync` 内存 Protobuf 拦截）
> - Python 客户端：[src/wxr/agent.py](../src/wxr/agent.py)
> - 底层逆向结构分析：[docs/PRIVATE_INTERFACES.md](./PRIVATE_INTERFACES.md)

---

## 目录

- [0. 快速启动、环境变量、鉴权与状态码规范](#0-快速启动环境变量鉴权与状态码规范)
- [1. 全量接口快速索引](#1-全量接口快速索引)
- [2. 系统与引擎状态接口](#2-系统与引擎状态接口)
- [3. 免 SQLite 实时收消息（SSE）与 Webhook 推送](#3-免-sqlite-实时收消息sse与-webhook-推送)
- [4. 消息发送、撤回与拍一拍](#4-消息发送撤回与拍一拍)
- [5. 好友列表、群列表、模糊搜索与联系人/Oplog](#5-好友列表群列表模糊搜索与联系人oplog)
- [6. 群聊管理接口](#6-群聊管理接口)
- [7. 朋友圈（SNS）接口](#7-朋友圈sns接口)
- [8. 视频号、公众号与万能 Raw-PB 透传网关](#8-视频号公众号与万能-raw-pb-透传网关)
- [9. 本地 SQLite 历史读侧（需 `wxr init` 密钥）](#9-本地-sqlite-历史读侧需-wxr-init-密钥)
- [10. Python 直连 SDK（`wxr.agent`）与 Unix Socket 协议](#10-python-直连-sdkwxragent与-unix-socket-协议)
- [11. 常见踩坑排查与支持边界](#11-常见踩坑排查与支持边界)

---

## 0. 快速启动、环境变量、鉴权与状态码规范

### 0.1 启动 `wxr sendapi`

```bash
./wxr sendapi \
  --host 127.0.0.1 \
  --port 8779 \
  --token "<可选访问令牌>" \
  --webhook "http://127.0.0.1:9000/wechat-hook" \
  --webhook-secret "<可选HMAC密钥>" \
  --webhook-self-echo
```

| CLI 参数 | 对应环境变量 | 默认值 | 说明 |
|---|---|---|---|
| `--host` | — | `127.0.0.1` | HTTP 绑定地址（强烈建议只绑定本机 `127.0.0.1`） |
| `--port` | — | `8779` | HTTP 监听端口 |
| `--token` | `WXR_TOKEN` | 空（不鉴权） | 开启后所有请求必须带 `X-WXR-Token: <TOKEN>` 或 `?token=<TOKEN>`（`/health`、`POST`、`DELETE`、`SSE` 均校验，仅 `/` 控制台 HTML 按同规则放行） |
| `--webhook` | `WXR_WEBHOOK` | 空（不启用） | 收到新消息时异步 `POST` JSON 的接收地址，多个 URL 用英文逗号 `,` 分隔 |
| `--webhook-secret` | `WXR_WEBHOOK_SECRET` | 空（不签名） | Webhook 请求体 HMAC-SHA256 签名密钥，设置后附加 `X-WXR-Signature: sha256=<hex>` |
| `--webhook-self-echo` | `WXR_WEBHOOK_SELF_ECHO` | `false` | 设 `--webhook-self-echo` 或环境变量 `1`/`true`/`yes` 时，自己发出的消息也会推给 Webhook；默认仅推对方消息 |
| — | `WXR_AGENT_SOCK` | 自动探测 | 指定 `wxagent.sock` 路径。未设置时自动探测 `~/Library/Containers/com.tencent.xinWeChat/Data/tmp/wxagent.sock` 与 `$TMPDIR/wxagent.sock` 中可连接或最新修改者 |

### 0.2 免密钥 vs 需密钥能力对照

| 能力范围 | 是否需要 `wxr init` 主密钥 | 说明 |
|---|:---:|---|
| 实时收消息（SSE `mode=sync` / `mode=auto`） | ❌ 不需要 | 直接 Hook `wechat.dylib` 内存 `NewSyncResponse` 明文 |
| 异步 Webhook 推送（`/api/webhook`） | ❌ 不需要 | 基于 `newsync` 实时唤醒队列 |
| 发消息、撤回、拍一拍 | ❌ 不需要 | 走 `CoSendTextMessage` / `SendCgiCore`（注：带密钥时 `/api/send` 会附带 DB `receipt` 回查；无密钥 `receipt` 为 `null`） |
| 在线拉好友列表 / 已存通讯录群列表 / 在线模糊搜索（`/api/friends`） | ❌ 不需要 | 走 `initcontact` + `batchgetcontactbriefinfo` |
| 搜陌生人、查资料、加/通过/删好友 | ❌ 不需要 | 走 `searchcontact` / `getcontact` / `verifyuser` / `oplog` |
| 建群、拉人、踢人、审批、改群名、群公告、查群详情 | ❌ 不需要 | 全套群管理 CGI |
| 朋友圈发动态、点赞、评论、删动态/改私密、拉流 | ❌ 不需要 | 全套 SNS CGI |
| 视频号、公众号文章、万能 `/api/rawcgi` | ❌ 不需要 | 直接构造/透传 Protobuf Wire |
| 全量群（含**未存通讯录**的群）、历史联系人筛选（`/api/contacts`） | ✅ 需要 | 读本地 `contact.db` |
| 最近会话（`/api/chats`）、历史消息翻页（`/api/messages`）、消息关键字搜索（`/api/search`） | ✅ 需要 | 读本地 `session.db` / `Msg_*.db` |

### 0.3 全局响应格式与 HTTP / Agent 状态码

- **统一 JSON 响应头**：`Content-Type: application/json; charset=utf-8`、`Cache-Control: no-store`。
- **底层 CGI 接口通用返回信封**（所有底层 Raw-PB 封装接口均包含以下基础字段）：
  ```json
  {
    "ok": true,
    "task_id": 128,
    "err_type": 0,
    "err_code": 0,
    "ret": 0,
    "base_err": "",
    "error": "",
    "parsed": {
      "f1": { "f1": 0, "f2": "" },
      "f2": "..."
    },
    "resp_b64": "CgASAA=="
  }
  ```
  - `task_id`：微信底层 `CgiClient` 分配的自增任务 ID；
  - `err_type` / `err_code`：客户端传输层返回码（`0/0` 表示网络收包正常）；
  - `ret` / `base_err`：微信服务端 `BaseResponse.Ret` 与错误文案（`0` 表示业务成功）；
  - `parsed`：`wxagent` 内置零依赖 Protobuf 解码器自动还原出的字段树（`f<field_number>`，可阅读全部嵌套字符串、varint 和子消息）；
  - `resp_b64`：服务端原始响应 Protobuf 二进制字节的 Base64（可用自定义 `.proto` 或 Python 进一步精确解析）。
- **错误响应格式**：`{"ok": false, "code": <int>, "error": "<可读原因>", ...}`

| `code` | HTTP 状态码 | 含义 | 常见原因与排查 |
|---:|---:|---|---|
| `0` | `200` | 成功 | — |
| `1` | `400` | 参数错误 | 缺必填字段、`via`/`mode` 非法、Webhook URL 非法、请求体非合法 JSON |
| `2` | `404` | 未找到 | 接口路径不存在，或 UI 模式未定位到目标视图/输入框 |
| `3` | `409` | 前置状态未就绪 | 微信未登录（`self_wxid` 为空），或调用 DB 接口前未运行 `wxr init` |
| `4` | `500` | 底层/服务端失败 | 微信 CGI 返回非零 `err_type`/`err_code`/`ret`，或核心调用返回 0 |
| `5` | `502` | Agent 响应异常 | Socket 无响应或返回非 JSON |
| `6` | `409` | 二进制特征未解析 | 微信版本变动导致偏移失效，请运行 `./build/wxprobe` 诊断 |
| `7` | `503` | Agent 未连接 | `WeChat-wxr.app` 未启动，或 `wxagent.dylib` 未注入、`wxagent.sock` 不存在 |
| — | `401` | 鉴权失败 | 启动了 `--token`，但请求未带匹配的 `X-WXR-Token` 或 `?token=` |

---

## 1. 全量接口快速索引

| 分类 | 方法 | 路径 | 底层协议 (`cmdid`) / 数据源 | 密钥依赖 | 跳转 |
|---|---|---|---|---|---|
| 系统 | `GET` | `/` | 标准模块化控制台页面 `src/wxr/sendapi_ui/` | 免密钥 | [§2.1](#21-get--与-get-health) |
| 系统 | `GET` | `/health` | `agent ping` | 免密钥 | [§2.1](#21-get--与-get-health) |
| 系统 | `GET` | `/api/resolve` | Mach-O 偏移自愈与登录句柄状态 | 免密钥 | [§2.2](#22-get-apiresolve) |
| 系统 | `GET` | `/api/status` | Agent 详尽运行态与 UI 控件状态 | 免密钥 | [§2.3](#23-get-apistatus--get-apitree--get-apilog--post-apiping) |
| 系统 | `GET` | `/api/tree` | Qt 输入框视图与类信息诊断 | 免密钥 | [§2.3](#23-get-apistatus--get-apitree--get-apilog--post-apiping) |
| 系统 | `GET` | `/api/log` | Agent 最近 32 条调用耗时与结果环 | 免密钥 | [§2.3](#23-get-apistatus--get-apitree--get-apilog--post-apiping) |
| 系统 | `POST` | `/api/ping` | Agent Socket 探活 | 免密钥 | [§2.3](#23-get-apistatus--get-apitree--get-apilog--post-apiping) |
| 实时推送 | `GET` | `/api/events` | `newsync` (`138`) SSE 流 / DB 轮询 | `sync`/`auto` 免密钥 | [§3.2](#32-get-apieventssse-实时消息流) |
| 实时推送 | `GET`/`POST`/`DELETE` | `/api/webhook` | `newsync` (`138`) → 异步 HTTP POST | 免密钥 | [§3.3](#33-get--post--delete-apiwebhookwebhook-配置管理) |
| 实时推送 | `POST` | `/api/webhook/test` | 立即发送一条测试 Webhook 校验连通与验签 | 免密钥 | [§3.3](#33-get--post--delete-apiwebhookwebhook-配置管理) |
| 实时推送 | `GET` | `/api/sync/status` | 实时总线 `_SYNC_HUB` 与 `sync_hook` 状态 | 免密钥 | [§3.5](#35-get-apisyncstatus--post-apisynchook--get-apisyncrecent) |
| 实时推送 | `GET` | `/api/sync/recent` | 非阻塞拉取 `newsync` 内存队列最近消息 | 免密钥 | [§3.5](#35-get-apisyncstatus--post-apisynchook--get-apisyncrecent) |
| 实时推送 | `POST` | `/api/sync/hook` | 启用/停用进程内 `newsync` Hook | 免密钥 | [§3.5](#35-get-apisyncstatus--post-apisynchook--get-apisyncrecent) |
| 消息互动 | `POST` | `/api/send` | `CoSendTextMessage` / `newsendmsg` (`522`) / UI | 免密钥 | [§4.1](#41-post-apisend发送文本消息) |
| 消息互动 | `POST` | `/api/revoke` | `batchrevokemsg` (`24609`) / `revokemsg` (`594`) | 免密钥 | [§4.2](#42-post-apirevoke撤回消息) |
| 消息互动 | `POST` | `/api/pat` | `sendpat` (`849`) | 免密钥 | [§4.3](#43-post-apipat拍一拍) |
| 好友/群/搜索 | `GET` `POST` | `/api/friends` | `initcontact` (`851`) + `batchgetcontactbriefinfo` (`945`) | 免密钥 | [§5.1](#51-get--post-apifriends在线直拉好友--群列表--公众号--在线模糊搜索) |
| 好友/Oplog | `GET` `POST` | `/api/contacts/search` | `searchcontact` (`106`)（精确搜陌生人） | 免密钥 | [§5.2](#52-get--post-apicontactssearch精确搜陌生人--微信号--手机号) |
| 好友/Oplog | `POST` | `/api/contacts/get` | `getcontact` (`182`)（单批 ≤ 20） | 免密钥 | [§5.3](#53-post-apicontactsget批量获取联系人详细资料) |
| 好友/Oplog | `POST` | `/api/contacts/verify` | `verifyuser` (`137`) | 免密钥 | [§5.4](#54-post-apicontactsverify加好友--通过申请--拒绝) |
| 好友/Oplog | `POST` | `/api/contacts/delete` | `oplog` (`681`, `cmd_id=7`) | 免密钥 | [§5.5](#55-post-apicontactsdelete删除好友) |
| 好友/Oplog | `POST` | `/api/oplog` | `oplog` (`681`) 通用账户/联系人/群变更 | 免密钥 | [§5.6](#56-post-apioplog通用联系人与群-oplog) |
| 群聊管理 | `POST` | `/api/chatrooms/create` | `createchatroom` (`119`) | 免密钥 | [§6.1](#61-post-apichatroomscreate拉群建群) |
| 群聊管理 | `POST` | `/api/chatrooms/members/add` | `addchatroommember` (`120`) | 免密钥 | [§6.2](#62-post-apichatroomsmembersadd-与-invite拉人--邀请进群) |
| 群聊管理 | `POST` | `/api/chatrooms/members/invite` | `invitechatroommember` (`610`) | 免密钥 | [§6.2](#62-post-apichatroomsmembersadd-与-invite拉人--邀请进群) |
| 群聊管理 | `POST` | `/api/chatrooms/members/delete` | `delchatroommember` (`179`) | 免密钥 | [§6.3](#63-post-apichatroomsmembersdelete群踢人) |
| 群聊管理 | `POST` | `/api/chatrooms/members/approve` | `approveaddchatroommember` (`774`) | 免密钥 | [§6.4](#64-post-apichatroomsmembersapprove审批入群申请) |
| 群聊管理 | `POST` | `/api/chatrooms/topic` | `oplog` (`681`, `cmd_id=27`) | 免密钥 | [§6.5](#65-post-apichatroomstopic修改群名称) |
| 群聊管理 | `POST` | `/api/chatrooms/announcement` | `setchatroomannouncement` (`993`) | 免密钥 | [§6.6](#66-post-apichatroomsannouncement设置群公告) |
| 群聊管理 | `GET` `POST` | `/api/chatrooms/detail` | `getchatroominfodetail` (`223`) | 免密钥 | [§6.7](#67-get--post-apichatroomsdetail获取群详情与公告) |
| 朋友圈 | `POST` | `/api/sns/post` | `mmsnspost` (`209`) | 免密钥 | [§7.1](#71-post-apisnspost发布朋友圈) |
| 朋友圈 | `POST` | `/api/sns/like` | `mmsnscomment` (`213`, `type=1`) | 免密钥 | [§7.2](#72-post-apisnslike-与-post-apisnscomment点赞--评论--回复) |
| 朋友圈 | `POST` | `/api/sns/comment` | `mmsnscomment` (`213`, `type=2`) | 免密钥 | [§7.2](#72-post-apisnslike-与-post-apisnscomment点赞--评论--回复) |
| 朋友圈 | `POST` | `/api/sns/op` | `mmsnsobjectop` (`218`) | 免密钥 | [§7.3](#73-post-apisnsop删动态--设私密--删评论--取消赞) |
| 朋友圈 | `GET` `POST` | `/api/sns/timeline` | `mmsnstimeline` (`211`) | 免密钥 | [§7.4](#74-get--post-apisnstimeline--userpage--detail拉流与详情) |
| 朋友圈 | `GET` `POST` | `/api/sns/userpage` | `mmsnsuserpage` (`212`) | 免密钥 | [§7.4](#74-get--post-apisnstimeline--userpage--detail拉流与详情) |
| 朋友圈 | `GET` `POST` | `/api/sns/detail` | `mmsnsobjectdetail` (`210`) | 免密钥 | [§7.4](#74-get--post-apisnstimeline--userpage--detail拉流与详情) |
| 视频号/公众号 | `POST` | `/api/finder/call` | `finderinit`/`findersync`/`finderuserpagepreview` | 免密钥 | [§8.1](#81-post-apifindercall视频号接口) |
| 视频号/公众号 | `POST` | `/api/biz/appmsg` | `batchgetappmsg` (`2594`) | 免密钥 | [§8.2](#82-post-apibizappmsg批量读取公众号文章信息) |
| 万能网关 | `POST` | `/api/rawcgi` | 任意 `/cgi-bin/...` Raw Protobuf Wire 透传 | 免密钥 | [§8.3](#83-post-apirawcgi通用-protobuf-wire-透传网关) |
| 历史 DB | `GET` | `/api/contacts` | `contact.db`（全量好友与**全量群**、模糊搜） | 需 `wxr init` | [§9.1](#91-get-apicontacts本地全量联系人--群列表与模糊搜索) |
| 历史 DB | `GET` | `/api/chats` | `session.db` + `Msg_*.db`（最近会话） | 需 `wxr init` | [§9.2](#92-get-apichats最近会话列表) |
| 历史 DB | `GET` | `/api/messages` | `Msg_*.db`（消息列表与游标翻页） | 需 `wxr init` | [§9.3](#93-get-apimessages单会话历史消息与翻页) |
| 历史 DB | `GET` | `/api/search` | `Msg_*.db`（消息全文关键词模糊搜） | 需 `wxr init` | [§9.4](#94-get-apisearch跨会话消息正文模糊搜索) |

---

## 2. 系统与引擎状态接口

### 2.1 `GET /` 与 `GET /health`
- **`GET /`**：返回内置标准模块化控制台前端（[src/wxr/sendapi_ui/index.html](../src/wxr/sendapi_ui/index.html) + `/styles/*` + `/js/*`，支持 API 工作台、cURL/JS/Python 代码生成、实时消息流与 Webhook 配置）。
- **`GET /health`**：探活 HTTP 服务及 `wxagent.sock`。即使 Agent 离线也返回 HTTP `200`，通过外层 `ok` 区分是否就绪。
  ```bash
  curl -s http://127.0.0.1:8779/health
  ```
  ```json
  {
    "ok": true,
    "agent": {
      "pid": 40738,
      "version": "4.2.2",
      "windows": 1
    },
    "sock": "/var/folders/.../T/wxagent.sock",
    "ts": 1798102500
  }
  ```

### 2.2 `GET /api/resolve`
执行全引擎符号自愈并返回运行态登录信息，是接入前最重要的健康检查接口。
```bash
curl -s http://127.0.0.1:8779/api/resolve
```
- **关键响应字段说明：**
  | 字段 | 类型 | 含义 |
  |---|---|---|
  | `ok` | bool | 核心与 CGI 引擎均解析成功（`core_ok && cgi_ok`） |
  | `build` | string | 识别到的微信内部版本号（如 `"270857"`） |
  | `slide` | hex string | `wechat.dylib` 当前 ASLR 基址偏移 |
  | `core_ok` / `core_live` | bool | `CoSendTextMessage` 解析成功 / `SendMsgService` 活体单例已获取 |
  | `cgi_ok` | bool | `SendCgiCore` / `AsyncSendRequest` / `AccCtxRaw` 解析成功 |
  | `newsync_hook_ok` | bool | `newsync`（`cmdid=138`）`Buf2Resp` 地址与任务虚表已定位 |
  | `sync_hooked` / `sync_enabled` | bool | `newsync` 堆镜像虚表 Hook 是否已安装 / 是否处于启用采集态 |
  | `sync_seq` | int | 当前进程内已捕获的新消息序号 |
  | `self_wxid` / `self_uin` | string / uint64 | 当前登录微信的 `wxid` 与整数 `uin`（未登录时为空 / `0`） |

### 2.3 `GET /api/status` · `GET /api/tree` · `GET /api/log` · `POST /api/ping`
- `GET /api/status`：返回 `core_ok`、`core_live`、`cgi_ok`、`send_msg_svc` 指针、Qt UI 输入框 `object_ready` / `input_class`、`NSApp.isActive`、`windows` 等状态。
- `GET /api/tree`：返回定位到的 Qt 视图类与输入控件类（`{"view": "...", "input": "..."}`）。
- `GET /api/log`：返回 `wxagent` 进程内最近 32 条环形调用日志，用于定位某次调用耗时或 C++ 层报错。
- `POST /api/ping`：等价于 `agent.ping()`，用于验证 Socket 请求响应通路是否阻塞。

---

## 3. 免 SQLite 实时收消息（SSE）与 Webhook 推送

### 3.1 工作机制说明
1. `wxagent` 对 `AccCtxRaw` 持有的 `CgiClient` 安装堆镜像影子虚表，拦截 `StartTask`（`vt[5]`）；当 `cmdid == 138`（`/cgi-bin/micromsg-bin/newsync`）发起请求时，同步对 `CgiTask::vt[3]`（`Buf2Resp`）安装影子虚表拦截。
2. 当服务端下发增量消息或长连接推送唤醒 `newsync` 回包时，微信完成链路解包和协议层解密后，`Buf2Resp` 中的 `AutoBuffer` 已经是明文 `micromsg.NewSyncResponse` Protobuf。
3. `wxagent` 在内存中直接提取 `CmdList` → `CmdItem(cmd_id == 5)` → `AddMsg`，按 `new_msg_id` / `msg_seq` 去重并写入 512 槽位环形队列（带 `pthread_cond` 毫秒级唤醒），**完全不触碰任何 SQLite 文件或密钥**。
4. `sendapi` 守护线程 `_RealtimeSyncHub` 通过 `sync_poll` 长轮询持续拉取事件，规范化为统一消息事件对象后：
   - 广播到全部 `GET /api/events` SSE 连接；
   - 交由 `_WebhookHub`（4 线程异步池）并发 `POST` 给所有配置好的 Webhook URL。

### 3.2 `GET /api/events`（SSE 实时消息流）

- **Query 参数：**
  | 参数 | 类型 | 默认值 | 说明 |
  |---|---|---|---|
  | `mode` | string | `"auto"` | `"sync"`：强制走 `newsync` 实时流（**免 SQLite 密钥**）；`"db"`：强制走本地数据库轮询（需 `wxr init`）；`"auto"`：Agent 在线且 `sync_hook` 正常时自动走 `"sync"`，否则回落 `"db"` |
  | `chat` | string | 空（推送全部会话） | 仅接收指定会话；`"sync"` 模式下会匹配 `chat`、`from_user` 或 `to_user`；`"db"` 模式支持传入 `wxid`、群 ID、备注或群名 |
  | `seconds` | float | `600`（`sync`）/ `300`（`db`） | 单条 SSE 连接最长保持时间（秒） |

- **SSE 数据帧协议：**
  - `Content-Type: text/event-stream; charset=utf-8`、`Cache-Control: no-store`、`Connection: close`。
  - **首帧握手（`mode=sync`）**：
    ```text
    data: {"type": "hello", "mode": "newsync", "hooked": true, "seq": 9, "chat": ""}
    ```
  - **首帧握手（`mode=db` 未指定 `chat` / 指定 `chat`）**：
    - 未指定 `chat`：`data: {"type": "hello", "sessions": 120}`
    - 指定 `chat`：`data: {"type": "hello", "chat": "wxid_xxx", "last_id": 4567}`
  - **新消息帧**：`data: <JSON>\n\n`（字段定义见 [§3.4](#34-webhook-投递格式超时重试与-hmac-验签示例)）。
  - **心跳与结束**：`sync` 模式每 `15s` 无消息时输出 `: keepalive\n\n`；连接超时结束时输出 `: bye\n\n`。

```bash
# 免 SQLite 密钥实时监听全部会话新消息
curl -N "http://127.0.0.1:8779/api/events?mode=sync&seconds=3600"

# 仅监听指定群聊实时新消息
curl -N "http://127.0.0.1:8779/api/events?mode=sync&chat=123456@chatroom"
```

### 3.3 `GET / POST / DELETE /api/webhook`（Webhook 配置管理）

1. **`GET /api/webhook`**：查看当前 Webhook 列表、签名配置、累计统计和 `_SYNC_HUB` 状态。
   ```json
   {
     "ok": true,
     "enabled": true,
     "urls": ["http://127.0.0.1:9000/wechat-hook"],
     "has_secret": true,
     "self_echo": false,
     "stats": {
       "sent": 12,
       "failed": 0,
       "last_ts": 1798102600,
       "last_status": 200,
       "last_error": ""
     },
     "sync": {
       "running": true,
       "hooked": true,
       "seq": 12,
       "subscribers": 1,
       "self_wxid": "wxid_self",
       "last_error": ""
     }
   }
   ```

2. **`POST /api/webhook`**：运行时动态设置或更新 Webhook（设置有效 URL 后会自动启动 `_SYNC_HUB` 并启用 `sync_hook`）。
   - **JSON Body 参数：**
     | 字段 | 类型 | 必填 | 说明 |
     |---|---|---:|---|
     | `url` | string / string[] | 与 `urls` 二选一 | 单个 URL（或逗号分隔的多个 URL） |
     | `urls` | string[] | 与 `url` 二选一 | URL 字符串数组（去重保留顺序；全部必须满足 `http://` 或 `https://` 且含域名/端口） |
     | `secret` | string | 否 | HMAC-SHA256 签名密钥；不传则保持原值，传 `""` 则取消签名 |
     | `self_echo` | bool | 否 | 是否推送本账号自己发出的消息（默认 `false`） |
   - **异常响应**：若任意 URL 格式不合法，返回 HTTP `400` `{"ok": false, "error": "非法 webhook URL: ..."}`。

3. **`DELETE /api/webhook`**：清空所有 Webhook URL 与签名密钥（不影响正在连接的 SSE 订阅）。

4. **`POST /api/webhook/test`**：向当前已配置（或 Body 临时指定的 `url`）发送一条 `X-WXR-Event: test` 测试事件，同步返回投递状态码、错误信息与耗时毫秒数。

### 3.4 Webhook 投递格式、超时重试与 HMAC 验签示例

- **投递规则**：
  - 使用 4 线程 `ThreadPoolExecutor` 异步投递，不阻塞 `newsync` 采集循环；
  - 单次 HTTP `POST` 超时 **8.0 秒**；
  - 接收端返回任意 `2xx` 视为成功；返回 `4xx` 直接记录失败不再重试；若发生连接超时/网络异常或返回 `5xx`，等待 **0.3 秒** 后自动重试 **1 次**；
  - 请求头固定携带：
    - `Content-Type: application/json; charset=utf-8`
    - `User-Agent: wxr-sendapi/1`
    - `X-WXR-Event: message`
    - `X-WXR-Signature: sha256=<64位小写HMAC-SHA256十六进制摘要>`（配置 `secret` 时附带，签名原文为 UTF-8 编码后的完整 HTTP Body 字节）。

- **消息事件 JSON Schema（Webhook POST Body 与 SSE `mode=sync` 完全一致）：**
  ```json
  {
    "type": "message",
    "source": "newsync",
    "seq": 10,
    "msg_id": 1631208726,
    "new_msg_id": 8287051121387889586,
    "msg_seq": 826879956,
    "ts": 1798102494,
    "msg_type": 1,
    "kind": "文本",
    "chat": "123456@chatroom",
    "chat_name": "项目讨论群",
    "from_user": "123456@chatroom",
    "to_user": "wxid_self",
    "sender": "wxid_member01",
    "sender_name": "张三",
    "mine": false,
    "text": "下午三点开会",
    "raw_content": "wxid_member01:\n下午三点开会",
    "push_content": "张三: 下午三点开会"
  }
  ```

  | 字段 | 类型 | 详尽说明 |
  |---|---|---|
  | `type` | string | 固定为 `"message"` |
  | `source` | string | 固定为 `"newsync"`（`db` 轮询模式下无此字段或按数据库行字段返回） |
  | `seq` | int | 本次 `wxagent` 生命周期内单调递增的事件序号 |
  | `msg_id` | int | 服务端 32 位短消息 ID |
  | `new_msg_id` | int64 | 服务端全局唯一 64 位 `NewMsgId`（调用 `/api/revoke` 时直接传此字段） |
  | `msg_seq` | int | 微信同步协议流序号 |
  | `ts` | int | 消息创建秒级 Unix 时间戳（`CreateTime`） |
  | `msg_type` | int | 原始整型消息类型：常见有 `1` 文本、`3` 图片、`34` 语音、`43` 视频、`47` 表情、`48` 位置、`49` 应用卡片/引用/文件/转账通知 XML、`50` 音视频通话、`10000` 系统消息、`10002` 撤回通知 |
  | `kind` | string | 可读中文类型标签（如 `"文本"`/`"图片"`/`"语音"`/`"卡片"`/`"撤回"`；未映射类型返回 `"type<N>"`） |
  | `chat` | string | 会话 ID（群消息固定为 `...@chatroom`；私聊若别人发来为 `from_user`，自己发出为 `to_user`） |
  | `chat_name` | string | 自动解析的会话展示名（备注/昵称/群名；免密钥优先从在线好友缓存获取，未命中返回空串并触发异步预热） |
  | `from_user` | string | `AddMsg.FromUserName` 原始值 |
  | `to_user` | string | `AddMsg.ToUserName` 原始值 |
  | `sender` | string | 实际发送人 `wxid`（群聊消息已自动从 `raw_content` 剥离 `<wxid>:\n` 前缀作为 `sender`；私聊等于 `from_user`） |
  | `sender_name` | string | 自动解析的发送人展示名（备注/昵称/`push_content` 前缀兜底） |
  | `mine` | bool | 若 `sender == self_wxid` 或 `from_user == self_wxid` 则为 `true` |
  | `text` | string | 剥离群前缀后的纯正文（或 XML 原文） |
  | `raw_content` | string | `AddMsg.Content` 未加工原始全文 |
  | `push_content` | string | 微信通知栏摘要（如 `"张三: 下午三点开会"`） |

- **Webhook 接收端验签示例（Python / Node.js）：**
  ```python
  # Python (FastAPI / Flask / http.server)
  import hmac, hashlib

  def verify_signature(body_bytes: bytes, sig_header: str, secret: str) -> bool:
      expected = "sha256=" + hmac.new(secret.encode("utf-8"), body_bytes, hashlib.sha256).hexdigest()
      return hmac.compare_digest(expected, sig_header or "")
  ```
  ```javascript
  // Node.js (Express raw body)
  const crypto = require('crypto');
  function verifySignature(rawBuffer, sigHeader, secret) {
    const expected = 'sha256=' + crypto.createHmac('sha256', secret).update(rawBuffer).digest('hex');
    const a = Buffer.from(expected), b = Buffer.from(sigHeader || '');
    return a.length === b.length && crypto.timingSafeEqual(a, b);
  }
  ```

### 3.5 `GET /api/sync/status` · `POST /api/sync/hook` · `GET /api/sync/recent`
- **`GET /api/sync/status`**：查看实时同步总线状态。可选加 `?install=1`，会额外调一次 `agent sync_hook(enable=1)` 并将底层 Hook 状态放在 `agent` 字段一并返回。
- **`GET /api/sync/recent`**：非阻塞读取 `wxagent` 内存 512 槽环形队列中 `seq > since`（默认 `since=0`、`limit=30`）的最新标准化消息事件，适合无 Webhook 的轮询或 MCP 客户端使用。
- **`POST /api/sync/hook`**：JSON Body `{"enable": true}`（或 `false`）手动安装/开启或暂停 `newsync` 拦截。启用时会同时确保 `_SYNC_HUB` 后台线程启动。

> **MCP 封装入口**：[src/wxr/mcp.py](../src/wxr/mcp.py) 提供了基于 `:8779` 的解耦 MCP Server（`./wxr mcp` 支持 `stdio` 与 `--http :8780` 两种传输模式，`--profile` 与 `--allow-chats` 权限控制，`./wxr mcp --print-config` 可直接生成客户端配置）。

---

## 4. 消息发送、撤回与拍一拍

### 4.1 `POST /api/send`（发送文本消息）
支持 5 种发送路由，默认 `via="core"`（非 UI 内核发送 + 失败自动回落 `core->cgi`，完全不切换/不打扰桌面微信窗口）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `chat` | string | 与 `wxid` 二选一 | `""` | 收件人 `wxid`、群 ID（`...@chatroom`）、`filehelper`，或备注/群名（若已配 `wxr init` 会自动尝试按通讯录解析为 `wxid`） |
  | `wxid` | string | 与 `chat` 二选一 | `""` | 显式目标 `wxid`，传此字段跳过姓名解析直发 |
  | `text` | string | 是 | — | UTF-8 消息文本 |
  | `via` | string | 否 | `"core"` | 可选枚举：<br>- `"core"`：先调 `CoSendTextMessage`（对已有本地会话返回 `local_id`），若返回 `0` 且目标是 wxid 自动回落 `newsendmsg` CGI<br>- `"cgi"`：直接调 `/cgi-bin/micromsg-bin/newsendmsg`（`522`），即使本地没有历史会话也能直接送达，并立即返回服务端 `new_msg_id`<br>- `"auto"`：若目标是 wxid 先试 `core`，否则切 UI 窗口走 `slot`/`key`<br>- `"slot"`：定位 Qt 输入框，调用 `setPlainText` + `Send` 元方法<br>- `"key"`：聚焦窗口剪贴板粘贴模拟回车 |
  | `dry` | bool | 否 | `false` | 干跑探测：只检查目标路由与句柄是否就绪，**不真实发送** |
  | `switch_chat` | bool | 否 | `via != "core"` | 仅 UI 路线有效：发送前是否通过 `Cmd+F` 搜索并切换聊天会话 |
  | `action` | int | 否 | `0` | 仅 UI `slot` 路线透传给 `ChatInputView::Send(action)` 的整型参数 |

- **`curl` 与返回示例：**
  ```bash
  curl -s -X POST http://127.0.0.1:8779/api/send \
    -H 'Content-Type: application/json' \
    -d '{"wxid":"filehelper","text":"hello from cgi","via":"cgi"}'
  ```
  ```json
  {
    "ok": true,
    "via": "cgi",
    "task_id": 104,
    "wxid": "filehelper",
    "msg_id": 1631208800,
    "new_msg_id": 702216530442881701,
    "create_time": 1798100442,
    "ret": 0,
    "receipt": null
  }
  ```
  > `receipt` 说明：`true` 表示已在本地 DB 回查到落库记录；`false` 表示 2.5s 内未查到；`null` 表示未配置 `wxr init` 密钥（不代表发送失败）。

### 4.2 `POST /api/revoke`（撤回消息）
默认调用 `/cgi-bin/micromsg-bin/batchrevokemsg`（`cmdid=24609`）；传 `"batch": false` 时调用 `/cgi-bin/micromsg-bin/revokemsg`（`cmdid=594`）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `chat` / `to` | string | 是 | — | 所在私聊对方 `wxid` 或群 `...@chatroom`（无密钥可直传，有密钥也支持传备注自动解析） |
  | `svr_msg_id` / `new_msg_id` | uint64 | 是 | — | 服务端 64 位消息 ID（来自 `/api/send` `via="cgi"` 返回值，或 `newsync` 推送事件中的 `new_msg_id`） |
  | `local_id` | uint64 | 否 | `0` | 本地消息 ID |
  | `create_time` | uint64 | 否 | 当前时间戳 | 原消息创建时间戳（建议传发送时返回的 `create_time`） |
  | `batch` | bool | 否 | `true` | `true` 走 `batchrevokemsg`（推荐）；`false` 走 `revokemsg` |
  | `from` | string | 否 | 当前登录 `self_wxid` | 原消息发送者 |
  | `client_msg_id` | string | 否 | `<create_time>` | 客户端请求唯一 ID |
  | `scene` | int | 否 | 群 `1` / 私聊 `0` | 场景值 |

```bash
curl -s -X POST http://127.0.0.1:8779/api/revoke \
  -H 'Content-Type: application/json' \
  -d '{"chat":"filehelper","svr_msg_id":702216530442881701,"create_time":1798100442}'
```

### 4.3 `POST /api/pat`（拍一拍）
底层调用 `/cgi-bin/micromsg-bin/sendpat`（`cmdid=849`）。
- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `patted` / `to` / `wxid` | string | 是 | — | 被拍用户 `wxid` |
  | `chat` | string | 群拍必填 | 私聊默认等于 `patted` | 私聊留空或填对方 `wxid`；群拍填 `...@chatroom` |
  | `from` | string | 否 | `self_wxid` | 发起拍一拍的 `wxid` |
  | `client_msg_id` | string | 否 | `<from>_<patted>_<ts>` | 幂等串 |
  | `scene` | int | 否 | 群 `1` / 私聊 `0` | 场景值 |

```bash
# 群内拍一拍某成员
curl -s -X POST http://127.0.0.1:8779/api/pat \
  -H 'Content-Type: application/json' \
  -d '{"chat":"123456@chatroom","patted":"wxid_target"}'
```

---

## 5. 好友列表、群列表、模糊搜索与联系人/Oplog

### 5.1 `GET / POST /api/friends`（在线直拉好友 / 群列表 / 公众号 + 在线模糊搜索）

**不读取本地 SQLite**，直接通过 `initcontact`（`851`）按增量游标翻页获取全量同步名单，再按需分批（每批 80 个）调用 `batchgetcontactbriefinfo`（`945`，若不支持/无返回则按 20 个每批自动回落 `getcontact` `182`）补全昵称、群名、备注、拼音首字母、国家与头像。整个列表在内存中缓存 **120 秒**。

> **一个接口覆盖三个高频需求**：`kind=friend` 拉好友、`kind=chatroom` 拉群列表、`q=<关键词>` 做在线模糊搜索。

- **Query（`GET`）或 JSON Body（`POST`）参数：**
  | 参数 | 类型 | 默认值 | 说明 |
  |---|---|---:|---|
  | `kind` | string | `"all"` | 类别过滤：<br>- `"all"`：全部<br>- `"friend"`：个人好友<br>- **`"chatroom"`：群聊（`...@chatroom`）**<br>- `"official"`：公众号 / 服务号（`gh_*`）<br>- `"system"`：系统号（`filehelper`、`weixin` 等） |
  | `q` | string | `""` | **在线模糊搜索关键词**：对 `wxid`、`nickname`（好友昵称/群名）、`remark`（备注）、`py_initial`（拼音首字母）做大小写不敏感子串包含匹配。<br>当传入 `q` 且 `detail=1` 时，服务会全量扫完该 `kind` 下所有联系人的详细资料后再过滤，不会遗漏第 `limit` 条之后的目标 |
  | `detail` | bool/int | `1` / `true` | `1` 拉取并填充昵称/群名/备注/头像；`0` 只返回 `wxid` 与 `kind`（毫秒级最快） |
  | `limit` | int | `50` | 最多返回条数 |
  | `refresh` | bool/int | `0` / `false` | `1` / `true` 时绕过 120s 缓存向微信服务器强刷 |
  | `max_pages` | int | `25` | `initcontact` 最大翻页次数（每 `wxagent` 侧上限 100 页） |
  | `seq_wx` / `seq_cr` | int | `0` | 手动指定联系人/群同步游标（增量同步高级用法，传入非 0 时不写入默认全量缓存） |

- **常用场景示例：**
  ```bash
  # 1) 获取全部好友列表（免密钥，最多返回 200 条含备注/昵称）
  curl -s "http://127.0.0.1:8779/api/friends?kind=friend&detail=1&limit=200"

  # 2) 获取群聊列表（免密钥，返回已保存到通讯录的群 ID 与群名称）
  curl -s "http://127.0.0.1:8779/api/friends?kind=chatroom&detail=1&limit=200"

  # 3) 最快只拿全部群 ID（不补全群名称）
  curl -s "http://127.0.0.1:8779/api/friends?kind=chatroom&detail=0&limit=500"

  # 4) 在线模糊搜索好友（匹配昵称、备注、拼音首字母、wxid）
  curl -s "http://127.0.0.1:8779/api/friends?kind=friend&q=张三&detail=1"

  # 5) 在线模糊搜索群聊（匹配群名、备注、拼音首字母、群ID）
  curl -s "http://127.0.0.1:8779/api/friends?kind=chatroom&q=研发&detail=1"

  # 6) 强制刷新缓存后搜索
  curl -s -X POST http://127.0.0.1:8779/api/friends \
    -H 'Content-Type: application/json' \
    -d '{"kind":"all","q":"张","detail":true,"refresh":true,"limit":50}'
  ```

- **响应示例与字段说明：**
  ```json
  {
    "ok": true,
    "source": "cgi:initcontact+batchgetcontactbriefinfo",
    "self_wxid": "wxid_self",
    "seq_wx": 123456,
    "seq_cr": 78901,
    "continue": 0,
    "total": 488,
    "count": 2,
    "wxids": ["wxid_a", "123456@chatroom"],
    "friends": [
      {
        "wxid": "wxid_a",
        "kind": "friend",
        "nickname": "张三",
        "remark": "张同学",
        "country": "CN",
        "py_initial": "ZS",
        "sex": 1,
        "headimg": "https://wx.qlogo.cn/..."
      },
      {
        "wxid": "123456@chatroom",
        "kind": "chatroom",
        "nickname": "研发讨论群",
        "remark": "",
        "country": "",
        "py_initial": "YFTLQ",
        "sex": 0,
        "headimg": ""
      }
    ]
  }
  ```
  - `total`：该 `kind` 过滤后的总数量（`q` 过滤前）。
  - `count`：本次实际返回的 `friends` 条数（受 `q` 与 `limit` 限制）。
  - `continue`：`1` 表示服务器侧还有下一页未拉完，可增大 `max_pages` 或传本次 `seq_wx`/`seq_cr` 继续翻页。

#### 5.1.1 群列表与模糊搜索选型对照表
| 你的需求 | 推荐调用的接口 | 是否需 SQLite 密钥 | 特点与注意 |
|---|---|:---:|---|
| 获取好友列表 | `GET /api/friends?kind=friend&limit=200` | ❌ 不需要 | 在线直拉，120s 缓存 |
| 获取群列表（通讯录已保存） | `GET /api/friends?kind=chatroom&detail=1&limit=200` | ❌ 不需要 | 微信 `initcontact` 协议只返回“已保存到通讯录”的群 |
| 获取**全量群列表**（含未存通讯录的群） | `GET /api/contacts?kind=group&limit=1000` | ✅ 需 `wxr init` | 读本地 `contact.db` 全量群（注意参数值叫 **`group`**） |
| 获取最近有聊天消息的活跃群 | `GET /api/chats?limit=200` | ✅ 需 `wxr init` | 读 `session.db`，按最后消息时间倒序，过滤 `kind == "group"` |
| 在线模糊搜索好友 / 群 | `GET /api/friends?kind=all&q=<关键词>&detail=1` | ❌ 不需要 | 模糊匹配 `wxid`、`nickname`、`remark`、`py_initial` |
| 本地全库模糊搜索好友 / 群 | `GET /api/contacts?q=<关键词>&kind=group` | ✅ 需 `wxr init` | 模糊匹配 `name`、`username`、`alias`，覆盖未保存群 |
| 模糊搜索聊天消息内容 | `GET /api/search?q=<关键词>&chat=<可选>&days=30` | ✅ 需 `wxr init` | 在 `Msg_*.db` 做子串 `LIKE` 搜索 |
| 按微信号/手机号全网搜陌生人 | `GET /api/contacts/search?query=<微信号/手机号>` | ❌ 不需要 | 微信服务端接口，**只支持精确账号查找** |

### 5.2 `GET / POST /api/contacts/search`（精确搜陌生人 / 微信号 / 手机号）
底层调用 `/cgi-bin/micromsg-bin/searchcontact`（`cmdid=106`）。主要用于通过微信号/手机号/QQ号搜陌生人并获取加好友所需的 `v3_...` / `v4_...` 验证票据。

- **参数（Query 或 JSON Body）：**
  | 参数 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `query` / `q` / `wxid` | string | 是 | — | 对方微信号、手机号或 QQ 号 |
  | `op_code` | int | 否 | `0` | 操作码 |
  | `from_scene` | int | 否 | `1` | 搜索来源场景 |

### 5.3 `POST /api/contacts/get`（批量获取联系人详细资料）
底层调用 `/cgi-bin/micromsg-bin/getcontact`（`cmdid=182`）。用于按已知 `wxid` 列表查询完整 `ModContact` 字段（如签名、地区、群成员列表等）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `wxids` / `wxid` | string[] / string | 是 | — | 目标 `wxid` 列表（服务端限制单批最多 **20** 个，超过建议自行分批） |
  | `ticket` | string | 否 | `""` | 陌生人或加好友场景票据 |
  | `chatroom` | string | 否 | `""` | 来源群 ID `...@chatroom` |
  | `scene` | int | 否 | `0` | 查询场景 |

### 5.4 `POST /api/contacts/verify`（加好友 / 通过申请 / 拒绝）
底层调用 `/cgi-bin/micromsg-bin/verifyuser`（`cmdid=137`）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `wxid` / `to` / `value` | string | 是 | — | 目标 `wxid` 或 `searchcontact` 返回的 `v3_...@stranger` |
  | `action` | string | 否 | `"request"` | `"request"`（`opcode=2` 发验证申请）/ `"add"`（`opcode=1` 免验证直接添加）/ `"accept"`（`opcode=3` 通过好友申请）/ `"reject"`（`opcode=4` 拒绝） |
  | `opcode` | int | 否 | 按 `action` 映射 | 直接覆盖动作枚举值 |
  | `ticket` / `v4` | string | 否 | `""` | `searchcontact` 返回的 `v4` 加密验证票据 |
  | `antispam_ticket` | string | 否 | `""` | 反垃圾票据 |
  | `content` / `hello` | string | 否 | `""` | 申请附言 / 打招呼内容 |
  | `scene` | int | 否 | 有群 `14` / 默认 `3` | 添加来源场景（`3` 搜微信号，`14` 群聊，`15` 手机号等） |
  | `chatroom` | string | 否 | `""` | 从群内加人时填写共同所在群 `...@chatroom` |
  | `source_username` / `source_nickname` | string | 否 | `""` | 推荐人用户名/昵称 |

### 5.5 `POST /api/contacts/delete`（删除好友）
- **JSON Body：** `{"wxid": "wxid_target"}`（或用 `to`）。底层等价调用 `oplog` `cmd_id=7`（`DelContact`）。

### 5.6 `POST /api/oplog`（通用联系人与群 Oplog）
底层调用 `/cgi-bin/micromsg-bin/oplog`（`cmdid=681`，注意微信该协议请求体直接从 `CmdList` 开始，**不带** `BaseRequest`）。

- **快捷 `action` 用法：**
  | `action` | 对应 `cmd_id` | 需传参数 | 功能 |
  |---|---:|---|---|
  | `"delete_contact"` / `"del_contact"` | `7` | `wxid` | 删除联系人 |
  | `"mod_chatroom_topic"` | `27` | `chatroom`、`topic` | 修改群名称 |
  | `"mod_chatroom_displayname"` | `48` | `chatroom`、`wxid`、`display_name` | 修改群内备注/群昵称 |
- **原始通用透传用法：** 传自定义整型 `cmd_id`（`> 0`）与 `cmd_buf_b64`（该 `cmd_id` 对应 Oplog 子结构体的 Base64 Protobuf 编码），可执行任意未封装 Oplog 指令（如改备注、设星标、免打扰等）。

---

## 6. 群聊管理接口

> 下列全部接口**无需 SQLite 密钥**，直连微信服务端 CGI。如已配 `wxr init`，`chatroom`/`members` 也可填备注/群名自动转 `wxid`。

### 6.1 `POST /api/chatrooms/create`（拉群建群）
底层：`/cgi-bin/micromsg-bin/createchatroom`（`cmdid=119`）。
- **JSON Body：**
  - `members`（别名 `wxids`，`string[]`，必填）：初始群成员 `wxid` 列表（一般至少 2 个好友）。
  - `topic`（string，可选）：初始群名称。
- 可从响应 `parsed` 提取新建群的 `...@chatroom` ID。

### 6.2 `POST /api/chatrooms/members/add` 与 `invite`（拉人 / 邀请进群）
- **`/api/chatrooms/members/add`**（`addchatroommember` `120`）：40 人以下小群直接拉人进群。
  - Body：`{"chatroom": "123@chatroom", "members": ["wxid_a", "wxid_b"]}`（`members` 支持字符串数组或单字符串）。
- **`/api/chatrooms/members/invite`**（`invitechatroommember` `610`）：群开启确认或超过 40 人大群时发送入群邀请。
  - Body：`{"chatroom": "123@chatroom", "members": ["wxid_a"], "invite_scene": 0, "reason": "邀请你加入项目群"}`。

### 6.3 `POST /api/chatrooms/members/delete`（群踢人）
底层：`/cgi-bin/micromsg-bin/delchatroommember`（`cmdid=179`）。
- Body：`{"chatroom": "123@chatroom", "members": ["wxid_a"], "scene": 0}`。

### 6.4 `POST /api/chatrooms/members/approve`（审批入群申请）
底层：`/cgi-bin/micromsg-bin/approveaddchatroommember`（`cmdid=774`，无 `BaseRequest`）。
- **JSON Body：**
  - `chatroom`（别名 `room_name`，必填）：群 ID
  - `ticket`（必填）：入群确认系统消息 XML 中的审批票据 `ticket`
  - `inviter`（别名 `inviter_username`，可选）：邀请人 `wxid`
  - `members`（别名 `wxids`，可选）：被邀请人 `wxid` 列表

### 6.5 `POST /api/chatrooms/topic`（修改群名称）
底层：`oplog`（`cmd_id=27`）。
- Body：`{"chatroom": "123@chatroom", "topic": "新群名"}`（支持别名 `chat`、`name`）。

### 6.6 `POST /api/chatrooms/announcement`（设置群公告）
底层：`/cgi-bin/micromsg-bin/setchatroomannouncement`（`cmdid=993`）。
- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `chatroom` / `chat` | string | 是 | — | 群 ID |
  | `announcement` / `content` / `text` | string | 否 | `""` | 群公告文本（传空可用于清空公告） |
  | `xml_content` | string | 否 | `""` | 富文本公告 XML |
  | `flag` | int | 否 | `1` | 标志位 |
  | `is_save` | int | 否 | `1` | 是否保存 |

### 6.7 `GET / POST /api/chatrooms/detail`（获取群详情与公告）
底层：`/cgi-bin/micromsg-bin/getchatroominfodetail`（`cmdid=223`）。
- **参数：** `chatroom`（或 `chat`，必填）。可用于查群公告正文、公告发布者、公告时间戳、版本号等信息。
```bash
curl -s "http://127.0.0.1:8779/api/chatrooms/detail?chatroom=123456@chatroom"
```

---

## 7. 朋友圈（SNS）接口

> 下列全部接口**无需 SQLite 密钥**，注意朋友圈对象 ID（`id` / `sns_id`）通常是无符号 64 位整数（请使用 JSON 整数或确保不丢失 64 位精度）。

### 7.1 `POST /api/sns/post`（发布朋友圈）
底层：`/cgi-bin/micromsg-bin/mmsnspost`（`cmdid=209`）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `text` / `content` / `desc` | string | `text`/`url`/`xml` 三选一 | `""` | 朋友圈文案正文（非 `xml` 模式下自动进行 XML 转义拼装 `<TimelineObject>`） |
  | `url` / `content_url` | string | 否 | `""` | 分享网页链接；传入时 `contentStyle=3`（链接卡片），否则为 `2`（纯文本） |
  | `title` | string | 否 | `""` | 链接卡片标题 |
  | `xml` | string | 否 | `""` | 完整 `<TimelineObject>...</TimelineObject>` 原文（如发图文、视频号卡片，传此字段时忽略自动拼接模板） |
  | `privacy` | int | 否 | `0` | `0` 公开；`1` **仅自己可见**（强烈建议自动化测试先用 `privacy: 1`） |
  | `with_users` | string[] | 否 | `[]` | 提醒谁看（`@`）的 `wxid` 列表 |
  | `client_id` | string | 否 | `wxagent_sns_<ts>` | 客户端幂等去重 ID |
- 成功后可从返回 JSON 的 `parsed` 提取刚发布的 64 位朋友圈 `id`。

```bash
# 发一条仅自己可见的纯文本朋友圈
curl -s -X POST http://127.0.0.1:8779/api/sns/post \
  -H 'Content-Type: application/json' \
  -d '{"text":"hello moments from wxr","privacy":1}'
```

### 7.2 `POST /api/sns/like` 与 `POST /api/sns/comment`（点赞 / 评论 / 回复）
底层：`/cgi-bin/micromsg-bin/mmsnscomment`（`cmdid=213`）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `id` / `sns_id` | uint64 | 是 | — | 64 位朋友圈动态 ID |
  | `action` | string | 否 | `/like` 默认 `"like"`；`/comment` 默认 `"comment"` | `"like"`（`type=1`）或 `"comment"`（`type=2`） |
  | `content` / `text` | string | `comment` 必填 | `""` | 评论内容 |
  | `parent_id` | uint64 | 否 | 等于 `id` | 所属动态 ID |
  | `to` / `to_username` | string | 否 | `""` | 回复某人的评论时填对方的 `wxid` |
  | `reply_comment_id` | uint64 | 否 | `0` | 回复哪条评论的 `comment_id` |
  | `source` | int | 否 | `0` | 操作来源（如主页/详情页 `0`） |

### 7.3 `POST /api/sns/op`（删动态 / 设私密 / 删评论 / 取消赞）
底层：`/cgi-bin/micromsg-bin/mmsnsobjectop`（`cmdid=218`）。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 说明 |
  |---|---|---:|---|
  | `id` / `sns_id` | uint64 | 是 | 64 位朋友圈动态 ID |
  | `action` | string | 与 `op_type` 二选一 | - `"delete"` / `"delete_post"`（`op_type=1`）：删除动态<br>- `"set_privacy"` / `"private"`（`op_type=2`）：设为仅自己可见<br>- `"cancel_privacy"` / `"public"`（`op_type=3`）：设为公开<br>- `"delete_comment"`（`op_type=4`）：删除自己的评论（需配合 `comment_id`）<br>- `"unlike"` / `"cancel_like"`（`op_type=5`）：取消点赞 |
  | `op_type` | int | 否 | 直接传入数字操作码 `1..5` |
  | `comment_id` | uint64 | 删评论时必填 | 要删除的评论 ID |
  | `ext_b64` | string | 否 | 自定义扩展负载 Base64（通常无需手填） |

### 7.4 `GET / POST /api/sns/timeline` · `userpage` · `detail`（拉流与详情）
| 接口 | 参数（Query / Body） | 说明 |
|---|---|---|
| `/api/sns/timeline` | `max_id`（`0`）、`min_filter_id`（`0`）、`first_page_md5`（`""`）、`last_request_time`（`0`） | 拉取朋友圈信息流。首刷全部留空；下一页将本页最后一条的 `id` 作为 `max_id` 传入 |
| `/api/sns/userpage` | `username` / `wxid`（不传默认自己）、`max_id`、`first_page_md5`、`source` | 拉取自己或指定好友的个人朋友圈相册 |
| `/api/sns/detail` | `id` / `sns_id`（必填）、`group_detail`（`0`） | 拉取单条朋友圈动态全文、图片 URL 列表、点赞列表与完整评论列表 |

---

## 8. 视频号、公众号与万能 Raw-PB 透传网关

### 8.1 `POST /api/finder/call`（视频号接口）
- **JSON Body：**
  | `action` 值 | 对应 CGI (`cmdid`) | 主要参数 | 说明 |
  |---|---|---|---|
  | `"finderinit"`（默认） | `/cgi-bin/micromsg-bin/finderinit` (`3930`) | `userver`（默认 `20240000`） | 视频号客户端初始化 |
  | `"findersync"` | `/cgi-bin/micromsg-bin/findersync` (`3565`) | `selector`、`scene`、`key_buf_b64`、`userver` | 视频号消息/动态同步 |
  | `"finderuserpagepreview"` / `"finder_preview"` | `/cgi-bin/micromsg-bin/finderuserpagepreview` (`6611`) | `finder_username` / `username`（必填）、`userver` | 拉取视频号作者主页预览 |

### 8.2 `POST /api/biz/appmsg`（批量读取公众号文章信息）
底层：`/cgi-bin/mmbiz-bin/batchgetappmsg`（`cmdid=2594`）。
- **JSON Body：** `{"urls": ["https://mp.weixin.qq.com/s/xxxx"], "scene": 0, "subscene": 0}`（也可用单字符串 `url`）。

### 8.3 `POST /api/rawcgi`（通用 Protobuf Wire 透传网关）
凡未单独封装 HTTP 路由的微信内部 CGI，都可通过此网关直接传入 URI、协议号和二进制 Protobuf 请求体发包。

- **JSON Body：**
  | 字段 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `uri` | string | 是 | — | 微信 CGI 路径，例如 `"/cgi-bin/micromsg-bin/getprofile"` |
  | `cmdid` | int | 否 | 自动按 `uri` 查找 | 微信服务端协议号；`wxagent` 已内置 100+ 常见 CGI 的 `URI -> cmdid` 映射（如 `getprofile`、`sendpat`、`newsendmsg` 等），未知 CGI 显式传入 `cmdid` 即可 |
  | `req_b64` | string | 否 | `""` | Base64 编码的 Protobuf 请求体（不含或含 `BaseRequest` 由下一参数控制） |
  | `with_basereq` | int | 否 | `1` | `1` 自动在最前方拼接 field 1 `BaseRequest`（自动注入当前号 `SessionKey`/`Uin`/`DeviceId`/`ClientVersion`/`Scene`）；若原协议无 `BaseRequest`（如 `oplog`、`initcontact`、`newsendmsg`）或你已自行编码，传 `0` |
  | `scene` | int | 否 | `0` | 写入自动构造的 `BaseRequest.Scene` |

```bash
# 示例：调用 getprofile (cmdid=118) 获取当前账号详细资料
curl -s -X POST http://127.0.0.1:8779/api/rawcgi \
  -H 'Content-Type: application/json' \
  -d '{"uri":"/cgi-bin/micromsg-bin/getprofile","cmdid":118,"req_b64":"","with_basereq":1}'
```

---

## 9. 本地 SQLite 历史读侧（需 `wxr init` 密钥）

> 以下 4 个只读接口通过 `wxq` / SQLCipher 直接查询本机解密后的微信数据库，**不依赖 `WeChat` 进程运行**，但前提是已通过 `./wxr init --account <账号目录> --key <64位HEX密钥>` 完成本地配置。未配置密钥时统一返回 HTTP `409`。

### 9.1 `GET /api/contacts`（本地全量联系人 / 全量群列表与模糊搜索）
读取本机 `contact/contact.db`（内存缓存 **120 秒**）。最大优势在于：**不仅包含已保存的好友和群，还包含大量“未保存到通讯录但曾有消息/同步记录的群聊”**。

- **Query 参数：**
  | 参数 | 类型 | 默认值 | 说明 |
  |---|---|---|---|
  | `kind` | string | `""`（全部） | 过滤类别：**`group`（群聊，注意与在线接口的 `chatroom` 区分）**、`person`（个人/好友）、`official`（公众号）、`filehelper`（文件传输助手） |
  | `q` | string | `""` | **模糊搜索关键词**：匹配 `name`（优先取备注、其次昵称、再微信号）、`username`（`wxid` / 群 ID）、`alias`（微信号），大小写不敏感 |
  | `limit` | int | `8000` | 最多返回条数 |

- **响应示例与示例命令：**
  ```bash
  # 本地全量群列表中模糊搜索“项目”
  curl -s "http://127.0.0.1:8779/api/contacts?kind=group&q=项目&limit=500"
  ```
  ```json
  {
    "ok": true,
    "count": 1,
    "contacts": [
      {
        "username": "123456@chatroom",
        "name": "项目沟通群",
        "remark": "",
        "nick": "项目沟通群",
        "alias": "",
        "kind": "group",
        "local_type": 2
      }
    ]
  }
  ```

### 9.2 `GET /api/chats`（最近会话列表）
读取 `session/session.db` 并校验对应 `Msg_*.db` 消息表是否存在，按 `last_ts` 倒序排列（内存缓存 **20 秒**；自动排除 `gh_*` 订阅号容器）。
- **Query 参数：** `limit`（默认 `200`）。
- **返回单条结构：** `{"username", "name", "kind" ("person"|"group"|"filehelper"), "last_ts", "unread", "summary", "table"}`。

### 9.3 `GET /api/messages`（单会话历史消息与翻页）
读取指定会话的 `Msg_*.db`（按 `local_id` 升序排列返回给调用方阅读）。

- **Query 参数：**
  | 参数 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `chat` | string | 是 | — | 会话 `wxid`、群 ID、备注名、群名或微信号（内部自动通过 `core.resolve` 归一） |
  | `limit` | int | 否 | `20` | 返回条数 |
  | `before` | int | 否 | — | 仅返回 `local_id < before` 的更早消息（**推荐翻页游标**：直接传上次响应中的 `next_before`） |
  | `after` | int | 否 | — | 仅返回 `create_time > after` 之后的新消息（Unix 秒级时间戳） |
  | `before_ts` | int | 否 | — | 仅返回 `create_time < before_ts` 之前的消息（Unix 秒级时间戳） |

- **响应示例：**
  ```json
  {
    "ok": true,
    "chat": "张三",
    "resolved": "wxid_zhangsan",
    "count": 20,
    "next_before": 1042,
    "messages": [
      {
        "id": 1042,
        "ts": 1798100100,
        "type": "文本",
        "from": "张三",
        "sender": "wxid_zhangsan",
        "mine": false,
        "text": "收到，明天见",
        "raw_len": 15
      }
    ]
  }
  ```

### 9.4 `GET /api/search`（跨会话消息正文模糊搜索）
并发检索最近会话分表中的 `message_content LIKE '%<q>%'`（已自动过滤非文本杂讯并裁剪摘要）。

- **Query 参数：**
  | 参数 | 类型 | 必填 | 默认值 | 说明 |
  |---|---|---:|---|---|
  | `q` | string | 是 | — | 搜索关键字（子串模糊匹配） |
  | `chat` | string | 否 | 空（全库全部会话） | 限定某一个会话（支持 `wxid`、群 ID、备注或群名） |
  | `days` | float | 否 | `30` | 仅检索最近 N 天内的消息，避免全库长跨度全表扫描 |
  | `limit` | int | 否 | `50` | 最多返回命中条数（按时间倒序） |

- **响应示例：**
  ```bash
  curl -s "http://127.0.0.1:8779/api/search?q=合同&days=90&limit=20"
  ```
  ```json
  {
    "ok": true,
    "q": "合同",
    "count": 1,
    "hits": [
      {
        "chat": "123456@chatroom",
        "chat_name": "商务合作群",
        "id": 8832,
        "ts": 1798001200,
        "wxid": "wxid_partner",
        "text": "最新版合同已发邮箱请查收"
      }
    ]
  }
  ```

---

## 10. Python 直连 SDK（`wxr.agent`）与 Unix Socket 协议

如果你的自动化脚本跑在同一台 Mac 上，既可以请求 `127.0.0.1:8779` HTTP 接口，也可以直接 `import wxr.agent`，跳过 HTTP 进程直接通过 Unix Domain Socket 与微信进程内的 `wxagent.dylib` 通信。

### 10.1 `wxr.agent` 常用 Python API

```python
from wxr import agent as A

# 1. 检查探活与解析状态
print(A.available(), A.ping())
info = A.resolve()
print(info["cgi_ok"], info["newsync_hook_ok"])

# 2. 在线直拉全量好友与群 wxid（免密钥）
res = A.friends(max_pages=25)
chatrooms = [u for u in res["wxids"] if u.endswith("@chatroom")]

# 3. 免 UI 发文本、拍一拍、撤回
send_res = A.send("filehelper", "hello from sdk", via="cgi")
A.revoke("filehelper", svr_msg_id=send_res["new_msg_id"], create_time=send_res["create_time"])
A.pat("123456@chatroom", "wxid_target")

# 4. 朋友圈
sns = A.sns_post(text="仅自己可见测试", privacy=1)
tl = A.sns_timeline()

# 5. 免 SQLite 实时拉取 newsync 新消息（长轮询）
A.sync_hook(True)
cursor = 0
while True:
    poll = A.sync_poll(since=cursor, timeout_ms=20000, limit=50)
    cursor = poll.get("seq", cursor)
    for ev in poll.get("events", []):
        print(ev["msg_type"], ev["from_user"], ev["sender"], ev["text"])
```

### 10.2 Unix Socket 换行 JSON-RPC 线协议
任意语言（Go / Rust / Node.js / Shell `socat`）也可直接连接 `$TMPDIR/wxagent.sock`：
- **请求格式**（单行 JSON + `\n`）：`{"id":"<任意请求ID>","op":"<操作名>",...参数}\n`
- **响应格式**（单行 JSON + `\n`）：`{"id":"<原ID>","ok":true,"code":0,"data":{...}}\n`
- **`op` 枚举：**
  `ping`、`status`、`locate`、`tree`、`log`、`resolve`、`hook`、`capture`、`send`、`key`、`dat_keys`、`friends`、`sync_hook`、`sync_poll`、`rawcgi`、`pat`、`revoke`、`search_contact`、`get_contact`、`verifyuser`、`del_contact`、`oplog`、`chatroom`、`sns_post`、`sns_comment`、`sns_op`、`sns_feed`、`finder_biz`。

---

## 10.5 多媒体解密与转码（`.dat` V1/V2 · `WXGF` · `SILK_V3` / `VoiceOpus` · 视频/文件定位）

支持零第三方依赖解密微信 4.x `.dat` 图片（V2 分段 AES-128-ECB + XOR、V1、经典单字节 XOR），并通过微信包内 `Resources/MultiMediaDyn.framework` 将 `WXGF`/`WxAM` 转为标准 `JPEG/PNG/GIF`，将 `#!SILK_V3` / `#!OPUS_RAW_V1` 语音转为 `WAV`（支持直接传入或按 `svr_id` 查 `media_*.db`），以及按 `md5` 查 `hardlink.db` 定位图片 `.dat`、视频 `.mp4`（含 `_thumb.jpg`）与文件附件。

- **`GET /api/media/keys`（可选 `?refresh=1`）** / **`POST /api/media/keys`**
  - 提取、刷新或写入 `.dat` 加解密密钥（优先调 `wxagent` `dat_keys` 提取当前登录 `AccountContext` 密钥并缓存在 `~/.config/wxr/dat_keys.json`，支持从磁盘 `*_t.dat` 自动推断 `xor_key`）。
- **`GET /api/media/lookup?md5=...`** / **`POST /api/media/lookup`**
  - 查询 `hardlink.db`（`image_hardlink_info_v4` / `video_hardlink_info_v4` / `file_hardlink_info_v4` + `dir2id`），定位图片 `.dat`、视频 `.mp4` 及缩略图路径。
- **`POST /api/media/inspect`**
  - JSON Body：`{"path": "..."}` 或 `{"data_b64": "..."}` —— 只读检测容器版本（`dat_v2`/`dat_v1`/`dat_xor`/`plain`）、`aes_size`/`xor_size`、推断 `xor_key` 与 `WXGF` 宽高帧数。
- **`POST /api/media/decode`**
  - JSON Body：`{"path": "..."}` / `{"md5": "..."}` / `{"svr_id": ...}` / `{"data_b64": "..."}`（可选 `decode_wxgf`、`xor_key`、`aes_key`、`return_b64`）。返回解码后的 `output` 路径、`format`、`mime` 与可选 `output_b64`。
- **`GET /api/media/file?path=...`**（同样支持 `?md5=...` 或 `?svr_id=...`）
  - 直接按二进制流返回解码后的图片、`WAV` 音频或 `.mp4` 视频（`image/jpeg`、`image/png`、`image/gif`、`audio/wav`、`video/mp4`）。
- **CLI & MCP**：`./wxr media keys|inspect|decode|voice|lookup`，MCP 只读工具 `wx_decode_media`。

---

## 11. 常见踩坑排查与支持边界

1. **代码更新后旧 `:8779` 返回 `404 {"ok": false, "error": "无此接口"}`**
   - 说明终端里仍在运行更新前的旧版 `wxr sendapi` 进程；停掉旧进程后重新执行 `./wxr sendapi --port 8779` 即可。
2. **用同一台 Mac 的微信发消息给 `filehelper`，为什么 `newsync` Webhook / SSE 没推这条消息？**
   - 微信服务端对本端发往 `filehelper` 的 `newsendmsg` 请求直接在回包返回 `new_msg_id`，通常不再在同端 `NewSyncResponse` 重复下发 `AddMsg`。验证收消息请用手机端微信或另一联系人给当前号发消息。
3. **`/api/friends?kind=chatroom` 里的群数量比手机上少？**
   - 微信 `initcontact` 协议默认只同步**“已保存到通讯录”的群聊**。需要获取未保存到通讯录的历史群时，请配置 `wxr init` 密钥后调用 `GET /api/contacts?kind=group`。
4. **群名称/成员在 DB 接口和在线接口里分别用什么 `kind` 值？**
   - 在线接口 `GET /api/friends`：群是 `chatroom`，好友是 `friend`；
   - 本地 DB 接口 `GET /api/contacts`：群是 `group`，好友是 `person`。
5. **合规与边界说明**
   - 本项目所有能力仅用于个人自有账号/设备的本地数据互操作与自动化集成；`sendapi` 默认仅监听 `127.0.0.1`。
   - **红包与转账（`mmpay-bin`）不在实现范围内**：仅在 [PRIVATE_INTERFACES.md](./PRIVATE_INTERFACES.md#73-转账与红包-cgi仅静态协议边界记录不实现自动支付绕过) 记录静态协议边界，不封装支付密码、签名证书与资金划转调用。
