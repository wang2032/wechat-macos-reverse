# wxr 本地服务 · 完整接口文档（WeChat macOS 4.2.2）

> 本地 HTTP 服务 `wxr sendapi` 默认监听 `http://127.0.0.1:8779`（实现于 [sendapi.py](../src/wxr/sendapi.py)），通过进程内注入的 [`build/wxagent.dylib`](../tools/wxagent.mm)（Unix Socket 通信）直接调用微信 macOS 4.2.2 底层非 UI `SendCgiCore` / Protobuf Wire 协议与可选 UI 回落。

## 0. 服务启动与认证

| 项目 | 说明 |
|---|---|
| 监听地址 | `http://127.0.0.1:8779`（启动命令 `./wxr sendapi --host 127.0.0.1 --port 8779 [--webhook <URL>]`） |
| 协议层能力 | **无需配置本地 SQLite 密钥**（收消息流 `/api/events?mode=sync`、Webhook 推送、`/api/friends`、`/api/send`、`/api/revoke`、`/api/pat`、好友/群管理、朋友圈、视频号、公众号、`/api/rawcgi` 等全部直连微信底层 CGI） |
| 读历史库依赖 | 读历史 DB（`/api/chats` `/api/contacts` `/api/messages` `/api/search` 及 `/api/events?mode=db`）需先通过 `wxr init` 配置本地数据库密钥 |
| 实测版本 | 微信 macOS 4.2.2（`build 270855` / `270857` arm64 自愈动态解析） |
| 鉴权（可选） | 启动传 `--token <SECRET>` 或设 `WXR_TOKEN`；请求头 `X-WXR-Token: <SECRET>` 或查询参数 `?token=<SECRET>` |

### HTTP 状态码约定
| `agent code` | HTTP | 含义 |
|---|---|---|
| `0` | `200` | 成功（CGI 调用同时要求 `err_type=0, err_code=0, ret=0`） |
| `1` | `400` | 缺少必填参数或 JSON 格式错误 |
| `2` | `404` | 未找到目标类或 UI 控件 |
| `3` | `409` | 微信未登录（`AccountContext` / `self_wxid` 为空）或未配本地密钥 |
| `4` | `500` | 底层调用 / 服务端 CGI 返回非零 `ret` 错误 |
| `6` | `409` | 特征偏移未解析成功（用 `./build/wxprobe` 诊断） |
| `7` | `503` | `wxagent.dylib` 未注入或 Socket 未连接 |

---

## 1. 全量功能与端点总览

### 1.1 系统与引擎状态（免密钥）
| 方法 | 路径 | 功能说明 |
|---|---|---|
| GET | `/` | 内置单页控制台 |
| GET | `/health` | 检查服务存活、`WeChat` 进程 PID / 版本 / 窗口数 |
| GET | `/api/resolve` | 检查底层偏移自愈状态（`core_ok` / `cgi_ok` / `core_live` / `self_uin` / `self_wxid`） |
| GET | `/api/status` | Agent 详细运行状态与 `UI` 控件定位情况 |
| GET | `/api/tree` | 诊断用：Qt 输入控件对象树 |
| GET | `/api/log` | Agent 最近 32 条内部调用耗时与状态环 |
| POST | `/api/ping` | 探活 Agent Socket |

### 1.2 消息发送、撤回与互动（免密钥 · 非 UI）
| 方法 | 路径 | 底层 CGI / 实现 | 功能说明 |
|---|---|---|---|
| POST | `/api/send` | `newsendmsg` (`522`) / `CoSendTextMessage` | 发送文本消息（默认 `via="core"` 失败自动 `core->cgi`，支持显式 `via="cgi"` 直发，保留 `slot`/`key` UI 回落） |
| POST | `/api/revoke` | `batchrevokemsg` (`24609`) / `revokemsg` (`594`) | 按 `svr_msg_id`（即 `new_msg_id`）撤回消息 |
| POST | `/api/pat` | `sendpat` (`849`) | 私聊 / 群聊拍一拍 |

### 1.3 好友、联系人与通用 Oplog（免密钥 · 不读 SQLite）
| 方法 | 路径 | 底层 CGI | 功能说明 |
|---|---|---|---|
| GET / POST | `/api/friends` | `initcontact` (`851`) + `batchgetcontactbriefinfo` (`945`) | **直接走协议拉取全量好友 / 群 / 公众号 `wxid` 与昵称/备注**（含 120s 内存缓存，`refresh=1` 强刷） |
| GET / POST | `/api/contacts/search` | `searchcontact` (`106`) | 搜索陌生人 / 微信号 / 手机号（返回 `v3` / `v4` 验证票据等） |
| POST | `/api/contacts/get` | `getcontact` (`182`) | 按已知 `wxid` 列表查询联系人完整资料（单批服务端上限 20） |
| POST | `/api/contacts/verify` | `verifyuser` (`137`) | 添加好友（直接加/发验证申请）、通过好友申请、拒绝 |
| POST | `/api/contacts/delete` | `oplog` (`681`, `cmd_id=7`) | 删除好友（`DelContact`） |
| POST | `/api/oplog` | `oplog` (`681`) | 通用 Oplog（删好友 `7`、改群名 `27`、改群内昵称 `48`，或传自定义 `cmd_id` + `cmd_buf_b64`） |

### 1.4 群聊管理（免密钥 · 非 UI）
| 方法 | 路径 | 底层 CGI | 功能说明 |
|---|---|---|---|
| POST | `/api/chatrooms/create` | `createchatroom` (`119`) | 拉群建群 |
| POST | `/api/chatrooms/members/add` | `addchatroommember` (`120`) | 40 人以下直接拉人进群 |
| POST | `/api/chatrooms/members/invite` | `invitechatroommember` (`610`) | 需确认/大群发送入群邀请 |
| POST | `/api/chatrooms/members/delete` | `delchatroommember` (`179`) | 群踢人 |
| POST | `/api/chatrooms/members/approve` | `approveaddchatroommember` (`774`) | 群主/管理员审批入群申请 |
| POST | `/api/chatrooms/topic` | `oplog` (`681`, `cmd_id=27`) | 修改群名称 |
| POST | `/api/chatrooms/announcement` | `setchatroomannouncement` (`993`) | 发布/修改群公告 |
| GET / POST | `/api/chatrooms/detail` | `getchatroominfodetail` (`223`) | 获取群详情与公告信息 |

### 1.5 朋友圈（SNS，免密钥 · 非 UI）
| 方法 | 路径 | 底层 CGI | 功能说明 |
|---|---|---|---|
| POST | `/api/sns/post` | `mmsnspost` (`209`) | 发布朋友圈（自动拼装 `<TimelineObject>` XML，支持纯文本/链接与 `privacy=1` 仅自己可见） |
| POST | `/api/sns/like` | `mmsnscomment` (`213`, `type=1`) | 朋友圈点赞 |
| POST | `/api/sns/comment` | `mmsnscomment` (`213`, `type=2`) | 朋友圈评论 / 回复评论 |
| POST | `/api/sns/op` | `mmsnsobjectop` (`218`) | 删动态（`delete`）、设私密（`set_privacy`）、公开（`cancel_privacy`）、删评（`delete_comment`）、取消赞（`unlike`） |
| GET / POST | `/api/sns/timeline` | `mmsnstimeline` (`211`) | 拉取朋友圈信息流（支持 `max_id` 翻页） |
| GET / POST | `/api/sns/userpage` | `mmsnsuserpage` (`212`) | 拉取指定 `wxid` 个人相册（不传 `username` 默认自己） |
| GET / POST | `/api/sns/detail` | `mmsnsobjectdetail` (`210`) | 按动态 `id` 查询详情与评论赞列表 |

### 1.6 视频号 / 公众号 / 万能 Raw-PB 透传（免密钥 · 非 UI）
| 方法 | 路径 | 底层 CGI | 功能说明 |
|---|---|---|---|
| POST | `/api/finder/call` | `finderinit` (`3930`) / `findersync` (`3565`) / `finderuserpagepreview` (`6611`) | 视频号初始化、状态同步、主页预览 |
| POST | `/api/biz/appmsg` | `batchgetappmsg` (`2594`) | 批量获取公众号文章信息 |
| POST | `/api/rawcgi` | 任意 `/cgi-bin/...` | 通用 Protobuf Wire 透传网关（自动按 URI 解析 `cmdid` 并可前置 `BaseRequest`） |

### 1.7 免密钥实时收消息与 Webhook 推送（**无需 `wxr init` 密钥**）
| 方法 | 路径 | 底层机制 | 功能说明 |
|---|---|---|---|
| GET | `/api/events` | `newsync` Hook（`mode=auto\|sync`）或 DB 轮询（`mode=db`） | SSE 实时收消息流（agent 在线时 `auto` 自动走 `newsync` 免密钥毫秒级推送；不在线回落 DB 轮询） |
| GET / POST / DELETE | `/api/webhook` | `newsync` Hook → 异步 HTTP POST | 查询/设置/清空实时消息 Webhook（支持多 URL、`secret` HMAC-SHA256 `X-WXR-Signature`、`self_echo`） |
| GET / POST | `/api/sync/status` · `/api/sync/hook` | `CgiClient::vt[5]` + `newsync::Buf2Resp` | 查询或启停进程内 `newsync` 拦截状态与收包计数 |

### 1.8 本地 SQLite 历史读侧（**需要 `wxr init` 密钥**）
| 方法 | 路径 | 数据源 | 功能说明 |
|---|---|---|---|
| GET | `/api/chats` | `session.db` + `Msg_*.db` | 最近会话列表 |
| GET | `/api/contacts` | `contact.db` | 从本地 DB 读取联系人（支持历史缓存大库） |
| GET | `/api/messages` | `Msg_*.db` | 读取单会话历史消息（支持 `before` / `after` 游标翻页） |
| GET | `/api/search` | `Msg_*.db` | 跨会话消息全文搜索 |

---

## 2. 关于免 SQLite 实时收消息与 Webhook 推送

- **免密钥实时收消息（`NewSync` Hook）**：
  注入 `wxagent.dylib` 后，通过对 `CgiClient::vt[5]`（`StartTask`）与 `/cgi-bin/micromsg-bin/newsync`（`cmdid=138`）`CgiTask::vt[3]`（`Buf2Resp`）安装纯堆指针影子虚表，直接从内存 `AutoBuffer` 解出 `NewSyncResponse` → `CmdList` → `AddMsg`（`cmd_id=5`）明文 Protobuf 字段并写入唤醒队列，**无需任何 SQLite 密钥**。
- **Webhook 异步推送**：
  - 启动时通过 `--webhook http://127.0.0.1:9000/hook`（或环境变量 `WXR_WEBHOOK`）、`--webhook-secret <SECRET>` 开启；
  - 也可运行时通过 `POST /api/webhook` 动态设置，投递失败自动重试 1 次，并带可选签名头 `X-WXR-Signature: sha256=<hex>`。

---

## 3. 常用接口调用示例

### 3.1 检查引擎与登录态
```bash
curl -s http://127.0.0.1:8779/api/resolve
```
重点字段：`cgi_ok: true`、`core_live: true`、`self_wxid`（当前登录号 wxid）。

### 3.2 纯 CGI 获取好友 / 群 `wxid`（不读 SQLite）
```bash
# 拉取好友列表（kind 可选 all / friend / chatroom / official / system）
# q 支持按 wxid / nickname / remark / py_initial 过滤；refresh=1 强制忽略 120s 缓存
curl -s "http://127.0.0.1:8779/api/friends?kind=friend&q=测试&detail=1"

# 仅拉取全部群 ID（不查详细资料，最快）
curl -s "http://127.0.0.1:8779/api/friends?kind=chatroom&detail=0&limit=500"
```

### 3.3 发消息、拍一拍与撤回
```bash
# 发送文本（via="cgi" 直走 newsendmsg；via="core" 会先调 CoSendTextMessage，失败自动回落 core->cgi）
curl -s -X POST http://127.0.0.1:8779/api/send \
  -H 'Content-Type: application/json' \
  -d '{"chat":"filehelper","text":"hello from cgi","via":"cgi"}'

# 用上面返回的 new_msg_id 和 create_time 撤回
curl -s -X POST http://127.0.0.1:8779/api/revoke \
  -H 'Content-Type: application/json' \
  -d '{"chat":"filehelper","svr_msg_id":702216530442881701,"create_time":1798100442}'

# 拍一拍（私聊或群内拍某人）
curl -s -X POST http://127.0.0.1:8779/api/pat \
  -H 'Content-Type: application/json' \
  -d '{"chat":"123456@chatroom","patted":"wxid_target"}'
```

### 3.4 好友与群管理
```bash
# 搜人（获取 v3/v4 验证票据）
curl -s -X POST http://127.0.0.1:8779/api/contacts/search \
  -H 'Content-Type: application/json' \
  -d '{"query":"target_wxid_or_phone"}'

# 加好友 / 通过好友申请（action: request 发申请 / add 直接加 / accept 通过 / reject 拒绝）
curl -s -X POST http://127.0.0.1:8779/api/contacts/verify \
  -H 'Content-Type: application/json' \
  -d '{"wxid":"v3_xxx@stranger","action":"request","content":"你好","scene":3}'

# 删好友
curl -s -X POST http://127.0.0.1:8779/api/contacts/delete \
  -H 'Content-Type: application/json' \
  -d '{"wxid":"wxid_target"}'

# 拉群 / 加人 / 踢人 / 改群名 / 发公告 / 查群详情
curl -s -X POST http://127.0.0.1:8779/api/chatrooms/create \
  -H 'Content-Type: application/json' \
  -d '{"members":["wxid_a","wxid_b"],"topic":"测试群"}'

curl -s -X POST http://127.0.0.1:8779/api/chatrooms/members/add \
  -H 'Content-Type: application/json' \
  -d '{"chatroom":"123@chatroom","members":["wxid_c"]}'

curl -s -X POST http://127.0.0.1:8779/api/chatrooms/members/delete \
  -H 'Content-Type: application/json' \
  -d '{"chatroom":"123@chatroom","members":["wxid_c"]}'

curl -s -X POST http://127.0.0.1:8779/api/chatrooms/topic \
  -H 'Content-Type: application/json' \
  -d '{"chatroom":"123@chatroom","topic":"新群名"}'

curl -s -X POST http://127.0.0.1:8779/api/chatrooms/announcement \
  -H 'Content-Type: application/json' \
  -d '{"chatroom":"123@chatroom","announcement":"群公告内容"}'

curl -s "http://127.0.0.1:8779/api/chatrooms/detail?chatroom=123@chatroom"
```

### 3.5 朋友圈（发动态 / 点赞 / 评论 / 删除 / 拉流）
```bash
# 发一条仅自己可见的测试朋友圈（privacy=1 私密，privacy=0 公开）
curl -s -X POST http://127.0.0.1:8779/api/sns/post \
  -H 'Content-Type: application/json' \
  -d '{"text":"hello moments via wxr","privacy":1}'

# 拉取朋友圈主页流
curl -s "http://127.0.0.1:8779/api/sns/timeline"

# 点赞 / 评论 / 删除动态（id 为 64 位朋友圈 object_id）
curl -s -X POST http://127.0.0.1:8779/api/sns/like -H 'Content-Type: application/json' -d '{"id":14700000000000000}'
curl -s -X POST http://127.0.0.1:8779/api/sns/comment -H 'Content-Type: application/json' -d '{"id":14700000000000000,"content":"不错"}'
curl -s -X POST http://127.0.0.1:8779/api/sns/op -H 'Content-Type: application/json' -d '{"id":14700000000000000,"action":"delete"}'
```

### 3.6 视频号 / 公众号 / Raw-PB 透传
```bash
# 视频号初始化 / 同步 / 主页预览
curl -s -X POST http://127.0.0.1:8779/api/finder/call \
  -H 'Content-Type: application/json' \
  -d '{"action":"finderinit"}'

# 公众号文章批量读取
curl -s -X POST http://127.0.0.1:8779/api/biz/appmsg \
  -H 'Content-Type: application/json' \
  -d '{"urls":["https://mp.weixin.qq.com/s/xxxx"]}'

# 通用 Raw Protobuf Wire 透传（任意未单列 CGI）
curl -s -X POST http://127.0.0.1:8779/api/rawcgi \
  -H 'Content-Type: application/json' \
  -d '{"uri":"/cgi-bin/micromsg-bin/getprofile","cmdid":118,"req_b64":"","with_basereq":1}'
```

### 3.7 免 SQLite 实时收消息（SSE）与 Webhook 推送
```bash
# 1) 启动时直接挂载 Webhook（可不配 wxr init 密钥）
./wxr sendapi --port 8779 --webhook http://127.0.0.1:9000/hook --webhook-secret s3cret

# 2) 运行时动态设置 / 查询 / 清空 Webhook
curl -s -X POST http://127.0.0.1:8779/api/webhook \
  -H 'Content-Type: application/json' \
  -d '{"url":"http://127.0.0.1:9000/hook","secret":"s3cret","self_echo":false}'
curl -s http://127.0.0.1:8779/api/webhook
curl -s -X DELETE http://127.0.0.1:8779/api/webhook

# 3) 免密钥 SSE 实时收消息流（mode=sync 强制走 newsync Hook，auto 在 agent 在线时优先走 newsync）
curl -N "http://127.0.0.1:8779/api/events?mode=sync&seconds=300"
```

---

## 4. 边界与未支持范围

- **红包 / 转账（`mmpay-bin`）**：仅在 [PRIVATE_INTERFACES.md](./PRIVATE_INTERFACES.md#73-转账与红包-cgi仅静态协议边界记录不实现自动支付绕过) 记录了静态 URI 与路由（`transferplaceorder` / `receivewxhb` / `openwxhb` 等），**不封装**支付密码、安全证书与资金划转绕过逻辑。
- **DB 历史回溯**：Webhook 与 `mode=sync` 仅推送进程在线期间到达的新消息；读取离线历史记录与本地库搜索仍需 `wxr init` 配置主密钥。
