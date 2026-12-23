# 发送侧方案设计 · wxagent（进程内 Qt 元数据调用）

> 配套分析：`docs/SEND_ANALYSIS.md`。本文只讲「怎么做」，含协议、算法、失败处理、验收。
> 一句话：**注入 dylib → 自愈定位 `mmui::ChatInputView` → setText → 调 `Send` 槽 → 拿回执**；本地 HTTP 服务做前端。

---

## 1. 目标与非目标

**目标**
1. 从本机任一进程（CLI / HTTP 服务 / 脚本）发一条文本消息到指定会话，返回可判定成败的结果。
2. 不需要「辅助功能」授权，不抢用户焦点，微信可以在后台。
3. 版本升级后能自检失败并显式报错，而不是静默发错。

**非目标**：协议层伪造、批量群发、绕过风控、图片/文件（第二阶段用 `sendappmsg` 或 `InsertMessage`）。

---

## 2. 总体架构

```
┌──────────────┐   HTTP 127.0.0.1:8777      ┌───────────────────────────┐
│ 浏览器/脚本   │ ─────────────────────────► │ src/wxr/web/server.py     │
└──────────────┘                            │  /api/send  /api/agent    │
                                            └───────────┬───────────────┘
┌──────────────┐   CLI                       │           │ AF_UNIX
│ 终端          │ ── wxr send ──────────────► │ src/wxr/agent.py        │
└──────────────┘                             └───────────┬───────────────┘
                                                         │ JSON-lines
                                            ┌────────────▼───────────────┐
                                            │ ~/Library/Containers/...   │
                                            │  com.tencent.xinWeChat/    │
                                            │  Data/tmp/wxagent.sock     │
                                            └────────────┬───────────────┘
                                                         │
                              ┌──────────────────────────▼──────────────────────────┐
                              │ 微信主进程 (pid 21082)                                │
                              │  wxagent.dylib (arm64e)                              │
                              │   ├─ QtLocator: 扫 __DATA_CONST 找 metaobject/vtable  │
                              │   ├─ HeapScan:  找 ChatInputView 实例                 │
                              │   ├─ Send:      setPlainText → qt_metacall(Send)      │
                              │   └─ Fallback:  NSApp postEvent 键盘路径              │
                              └──────────────────────────────────────────────────────┘
```

三层职责：
- **Python 层**：会话名 → wxid 解析（读库，已有 `core.names()`）、校验、审计、HTTP/CLI 暴露。
- **传输层**：本地 AF_UNIX + JSON lines，一问一答带 `id`，超时可重试，不做长连接复用之外的假设。
- **dylib 层**：只做「在进程内能做的事」——定位对象、调槽、取回执；不含业务判断。

---

## 3. 为什么换传输（现有实现的缺陷）

现状是 `core.py:_inline_send()` 写 `wxsend.cmd`，dylib 轮询读、写 `wxsend.out`。问题：

| 缺陷 | 后果 |
|---|---|
| 文件当队列，无锁 | 并发两个请求互相覆盖，或读到上一次的残留结果 |
| 无请求 id | 无法判断 `wxsend.out` 是这次的结果还是上次的 |
| `pending` 中间态靠 sleep 猜 | 慢请求（>14s）误判超时，但消息其实发出去了 |
| 无错误码 | 只有 `ok ...` / `err:xxx` 字符串，前端无法分支 |
| 容器 tmp 权限 | 同机其他进程可读写，存在伪造请求面 |

新协议：`AF_UNIX` + 行分隔 JSON，带 `id`、`op`、`args`，响应带 `id`、`ok`、`code`、`data`、`ms`。socket 文件 `chmod 0600`，只允许同用户；`bind` 失败（沙箱限制）时自动回落到文件协议（保留兼容）。

---

## 4. 协议规格

### 4.1 请求
```json
{"id":"7f3a","op":"send","args":{"chat":"文件传输助手","text":"hello","dry":false}}
```
### 4.2 响应
```json
{"id":"7f3a","ok":true,"code":0,"data":{"via":"slot","chars":5,"send_result":"ok","cleared":true},"ms":182}
```
### 4.3 操作表

| op | args | 返回 | 说明 |
|---|---|---|---|
| `ping` | — | `{pid, version, active, windows}` | 存活 + 版本校验 |
| `status` | — | `{active, key_window, frontmost, object_ready, input_class, qt_version}` | 自检清单 |
| `locate` | — | `{found, vtable, metaobject, candidates}` | 重跑定位算法（版本升级后手动触发） |
| `tree` | `{depth=3}` | `[{cls,ptr,children}]` | dump 控件树，用于标定输入控件类 |
| `text` | `{text}` | `{ok, via}` | 只填输入框，不发送（安全测试用） |
| `send` | `{text, chat?, dry, action=0}` | 见上 | 填 + 发 + 回执 |
| `snap` | `{path}` | `{file,w,h}` | 窗口截图（校准用） |
| `key` | `{code, flags}` | `{ok}` | 兜底键盘路径（路线 B） |
| `log` | `{n=50}` | `[{ts,op,ok,code,note}]` | 进程内环形日志 |

错误码（`code`）：`0` 成功、`1` 参数错、`2` 未定位到 `ChatInputView`、`3` 未找到输入控件、`4` 槽调用失败、`5` 回执超时/未知、`6` 版本不匹配、`7` 通道不可用。

---

## 5. 对象定位算法（自愈）

目标：从「零符号」环境里拿到 `mmui::ChatInputView` 的**实例指针**和它的 `qt_metacall`。

### 5.1 已验证常量（4.2.0 / build 4066648118，arm64）

`build/wxprobe` 在静态模式下逐项核对过（不注入、不连微信）：

| 项 | 值 | 备注 |
|---|---|---|
| `ChatInputView` className | `0x99123a0` | `__DATA`，`vmaddr == fileoff` |
| 其 `stringdata`（QArrayData 数组） | `0x9912118` | 第 0 项 = className |
| `staticMetaObject` | `0x94389a8` | `__DATA_CONST`，6 个指针字段 |
| class vtable | `0x9463fb0` | `[0]=0` offset-to-top，`[1]=typeinfo` |
| `metaObject()` 槽 | vtable index **2** | 函数 `0x13150c`，体内 `ADRP+ADD` 到 metaobject |
| `qt_metacall` 槽 | vtable index **4** | 函数 `0x1316d4`（= metaObject index + 2） |
| `static_metacall` | `0x130fb8` | 存在 `staticMetaObject[24]` |
| `Send` | method id **8**，argc 1 | 槽，flags `0x0a` |
| `OnSend` / `OnSendResult` / `InsertMessage` | 0 / 1 / 11 | 前两个是信号，`InsertMessage` 是槽 |

三个容易踩的坑（都吃过）：

1. **指针是 chained fixup，不是绝对地址**。`__DATA`/`__DATA_CONST` 里的指针在文件里是
   `dyld_chained_ptr_64_rebase`（`LC_DYLD_CHAINED_FIXUPS`），直接按 8 字节读会得到荒谬值。
   静态分析必须先解 fixup（`wxprobe` 里 `apply_fixups()`，本镜像约 54.5 万个指针）。
2. **`metaObject()` 的 `ADRP` 不一定在函数开头**。有的类先几条 `LDR` 取 `d_ptr`，再 `ADRP`。
   要在前 24 条指令里找 `ADRP` + 紧随的 `ADD`/`LDR`，并校验目标确实是 `QMetaObject`。
3. **`QMetaObject::data` 里的 `methodData` 是 uint32 下标，不是字节偏移**。按字节加会读到垃圾，
   表现为「method 找不到」而不是崩溃。

### 5.2 四步（运行态）

1. **拿 metaobject**：扫 `__const` + `__DATA_CONST` 的 8 字节对齐位置当 `QMetaObject`，
   `[0]` 是 superdata（须落在镜像内）、`[8]` 是 stringdata；用 `stringdata[0]` 解 className
   与目标名比较。运行态指针已被 dyld 还原，不需要 fixup。
2. **拿 vtable**：扫只读段找 `w[0] == 0` 的位置，对 `w[1..8]` 里每条 `__text` 指针解
   `ADRP` 目标，等于第 1 步的 metaobject 即为 `metaObject()` 槽；该位置 − 8×index 就是 vtable 起点。
3. **拿实例**：`mach_vm_region_recurse` 遍历可写堆，找 `*(void**)obj == vtable` 的候选，
   再用 `*(void**)(*(char**)(obj+8)) == obj`（`d_ptr->q_ptr == self`）证伪。
4. **拿输入控件**：从实例 `d_ptr` 取 `children`（Qt6 `QList` 内联布局 / 指针布局两种都试），
   逐个用 vptr 解 className，命中 `QTextEdit` / `QLineEdit` / `mmui::ChatInputField` 即输入框。

### 5.3 槽调用

```
int qt_metacall(QMetaObject::Call c, int id, void **a);   // vtable index 4
```
- `c = 0`（`InvokeMetaMethod`），`id` = **本类方法表内的相对索引**（`Send` = 8）。
- Qt6 的 `qt_static_metacall` 内是 `switch(_id) { case 8: _t->Send((*reinterpret_cast<SendActionType*>(_a[1]))); }`，
  所以 `a[0]` 是返回值槽（可空），`a[1]` 指向参数。
- 文本不走参数：先对输入控件调 `setPlainText(QString)`（`QTextEdit`/`QLineEdit` 都有；
  `ChatInputField` 的 `setPlainText` 是 method id 25（跨基类累加后）），让状态机认为「用户输入过内容」，再调 `Send`。
- `QString` 用假对象：`{ref=100, size@8, alloc@16, offset=32}` + UTF-16 数据，Qt 只读不写这个
  头（`isStatic()` 为真时不会去减引用计数），所以不需要真实的 `QString` 分配器。

### 5.5 id 的运行时校验

不信任硬编码索引：按名字在 `QMetaObject::data` 里查。

```
data: [revision, className, classInfoCount, classInfoData,
       methodCount, methodData, propertyCount, propertyData, ...]
methods: base = data + methodData*4 ; entry i = base + i*20
         { nameIndex, argc, params, tag, flags }
```

用 `stringdata[nameIndex]` 与 `"Send"` 比较拿真实 id；拿不到就返回错误码 4（槽不可用），
不猜。这样 moc 顺序变了也只是「这个版本不支持」，不会打错槽。

---

### 5.3 运行态定位：踩过的三个坑（都已在代码里修）

静态 probe 全绿不等于进程内也能算对。把 dylib 注入到真进程后，连续踩了三个：

1. **live 模式反推 vtable 会给出错地址**。静态时靠"扫 __const 找指向 metaobject 的指针"是对的；
   在进程内因为读到的是已重定位内存、还叠加快照段，推出来的地址读下去是浮点数垃圾
   （实测 `0x13362ffb0` 读出 4 个 double）。改成：**已知类直接 `slide + 固定偏移`**
   （`ChatInputView` mo=0x94389a8 vt=0x9463fb0 mc=0x1316d4；`ChatInputField` mo=0x9438978
   vt=0x9463a40 mc=0x130e44），并用 stringdata 里的类名逐字校验，校验失败才回落动态扫。
2. **stringdata 是 ASCII 不是 UTF-16**。Qt 文档里 className 走 UTF-16，但这个构建里
   `stringdata + 0x288` 是 `"mmui::ChatInputView\0OnSend\0…"` 这样的 char 串
   （运行态实测 `0x12ee163a0`）。按 UTF-16 比会永远失败。
3. **扫描会扫到自己的栈**。`scan` 统计 vtable 命中时，`vtable` 作为参数本身就躺在当前线程栈上，
   于是每种 vtable 都"命中 2 次"、`first` 地址还都一样。判据要加：命中的对象 `d_ptr->q_ptr == self`
   才算实例（栈上那个当然不满足），统计里要把这种噪声单列。

修完之后的稳定输出（pid 12875 / build 270390 / slide 0x125504000）：

```
{"slide":"0x125504000","view":{"ok":true,"mo":"0x12e93c9a8","vt":"0x12e967fb0","mc":"0x1256356d4"},
 "field":{"ok":true,"mo":"0x12e93c978","vt":"0x12e967a40","mc":"0x125634e44"}}
```

### 5.4 为什么 `view: null` 不一定是算法坏了

`ChatInputView` 是**按会话创建**的。微信停在扫码窗口、或主窗口没打开任何会话时，
进程里就不存在这个实例 —— 实测这时 `QTextEdit`/`QLineEdit` 的命中数也是 0。
所以定位前先看 `scan`：`ChatInputView` 有实例才谈得上 `Send`。

## 6. 发送流程与回执

```
send(chat, text, action=0)
 ├─ 1 校验：非空、长度≤ 20000、chat 能解析成 wxid（或允许「当前会话」）
 ├─ 2 确保会话打开（可选）：
 │     chat 指定 → 走搜索（⌘F 路径）或置顶会话列表点击；
 │     未指定 → 用当前会话
 ├─ 3 定位：locate()（带缓存，5s 内复用）
 ├─ 4 填入：setPlainText(text) → 读回控件文本校验（防 setText 被业务层拦截）
 ├─ 5 触发：qt_metacall(Send, action)
 ├─ 6 回执（三选一，按强弱排序）：
 │     a. OnSendResult 信号（若可连接到内部 slot）
 │     b. 输入控件被清空（清空≠成功，但不清空=失败）
 │     c. DB 复核：Python 侧查 message_0.db 新增 mine 行（需主密钥）
 └─ 7 结果：{ok, code, via, chars, cleared, send_result}
```

失败处理：
- `code=2/3`（定位失败）→ 自动 `locate(force)` 重试一次；仍失败返回错误，提示「微信版本可能已变，运行 `wxr agent locate` 复标」。
- `code=4`（槽调用异常）→ 回落到路线 B（键盘），并标记 `via=key`。
- `code=5`（回执不确定）→ 返回 `ok=false, code=5`，但**不重试发送**（避免重复消息），前端提示人工确认。

幂等：不接受自动重发；调用方要重试必须显式带 `retry=true`，且只允许在 `code=2/3`（确定未发出）时重试。

---

## 7. 接收侧

两条通道，互不依赖：

| 通道 | 机制 | 延迟 | 前提 |
|---|---|---|---|
| 主：DB 轮询 | `wxr watch` 已实现：APFS 克隆快照 + `message_0.db` 增量读 | 1–3 s | 主密钥（`wxhook.dylib` 抓） |
| 辅：进程内 hook | `dylib` 在 `msg_send_succ` / 新消息插入路径打点（待实现） | <100 ms | 注入 + 偏移标定 |

本阶段接收仍走 DB 轮询；`/api/watch`（SSE）复用现有 watcher。进程内 hook 留作第二阶段，接口先占位（`op=subscribe` 返回 `not_implemented`）。

---

## 8. HTTP 服务（已实现，两档）

### 8.1 收发服务 `wxr sendapi` :8779（主入口）

独立进程，只做通道：**发消息不需要账号密钥**（走 agent），读消息/订阅才需要。
`src/wxr/sendapi.py` + `src/wxr/sendapi_ui.html`，纯 stdlib。

| 方法 | 路径 | 参数 | 说明 |
|---|---|---|---|
| GET | `/` | — | 控制台（状态、会话名+正文、发送、控件树、订阅流） |
| GET | `/health` | — | `{ok, agent:{pid,version,object_ready}, sock}`；agent 不在时 `ok=false, code=7` |
| GET | `/api/status` | — | agent 详情（定位状态、输入框类名） |
| GET | `/api/tree` | — | 控件树 dump，定位失败时看这个 |
| GET | `/api/log` | — | agent 侧环形日志 |
| POST | `/api/send` | `{chat,text,dry?,action?}` | 真发；回执 `receipt: true/false/null`（null=没配密钥，查不了） |
| GET | `/api/messages` | `?chat=&limit=&before=&after=&before_ts=` | 读消息/翻历史（要密钥，否则 409 + 提示）。`chat` 可传备注名/群名/wxid，服务端归一并回 `resolved`；`before` 是 `local_id` 游标，响应带 `next_before` 直接翻下一页；`before_ts/after` 按 `create_time` 过滤 |
| GET | `/api/search` | `?q=&chat=&days=&limit=` | 全文搜索（要密钥）。按会话分表 `LIKE` + 时间窗（默认 30 天），返回 `chat_name/ts/wxid/text` |
| GET | `/api/chats` | `?limit=` | 会话列表（要密钥）：`username/name/kind/last_ts/unread/summary/table` |
| GET | `/api/contacts` | `?q=&kind=&limit=` | 联系人/群/公众号（要密钥）：`username/name/remark/nick/alias/kind/local_type`；`kind` ∈ `person/group/official/filehelper` |
| GET | `/api/events` | `?chat=&seconds=` | SSE。带 `chat` 只推该会话；不带则推全部会话：`hello` + `backfill`(最近 3 个会话末 5 条) + `activity`(会话活跃) + `message`(新消息)。服务端 1.2s 轮询 `SessionTable`，只对变化的会话拉消息明细 |
| POST | `/api/ping` | — | 保活 |

错误映射：agent `code` → HTTP：7→503、1→400、2→404、3→409、4→500、6→409，其它→502。
所有 agent 调用串行化（`threading.Lock`），因为 dylib 侧是单连接。

安全默认：只绑 `127.0.0.1`；`--token`（或 `WXR_TOKEN`）开启后要求 `X-WXR-Token` 或 `?token=`。
给别的机器用只会是 `--host 0.0.0.0 --token …` 这一种显式选择。

读侧只读保护：`build/wxq` 只放行 `select` 开头的 SQL，`pragma …` 会被拒（`rc=6 readonly`），
所以表结构要从 `select sql from sqlite_master where name='contact'` 里解析列名——
`core.contacts()` 就是这么跨版本取列的，缺列不报错。

实时流不是网络层，是**本地库轮询**：微信自己走 mmtls 收消息，落库之后我们才读得到。
延迟 = 微信写库 + ≤1.2s 轮询 + 查询（约 0.3–0.5s），实测端到端 1.5–2.5s。
验证「没连网」的办法：`lsof -p $(pgrep -f wxr.sendapi) -a -i` 只有 `localhost:8779 LISTEN`；
抓进程还能看到它起的子进程就是
`build/wxq /tmp/wxsnap_<pid>/session.db <key> select … from SessionTable`。

两个已修的坑（都会让流「看起来通、其实没有正文」）：
1. **`type` 撞车**：消息字典自带 `type`（文本/图片…），`{"type":"message", **m}` 会被它盖掉，
   客户端只收到 `type:"文本"` 就丢了。现在统一走 `_msg_ev()`，消息类型放进 `kind`。
2. **会话行先于消息行提交**：`SessionTable.last_timestamp` 会比 `Msg_*` 的插入早几秒
   （实测 activity 到了、正文晚 4s）。所以活跃会话挂 10s pending 窗口，后续轮次把正文补推。

实时流的两段成本：`SessionTable` 快照 + 查询约 0.3s（443 会话），
命中变化才拉 `Msg_<md5>` 明细，所以空转时不碰大库。

### 8.2 助手服务 `wxr web` :8777（页面侧，已有）

保留原样，`POST /api/send` 内部仍走 `core.send`（dry 直返 → agent 优先 → 回落文件队列），
`GET /api/agent?op=` 直接转发 agent。两者可以同时开：8779 是通道，8777 是浏览/总结。

审计与白名单（`--allow`）留在 8777 侧，8779 只做通道，不叠策略。

### 9.0 热注入（不动官方 App，不退出，不扫码）

本机 SIP 已关闭，所以可以 `lldb -p <pid>` attach 到正在跑的微信，直接 `dlopen` 我们的 dylib：

```bash
make agent && ./tools/agent-inject.sh    # 自动找 pid → 复制到容器 tmp → lldb dlopen → ping
```

已实测（微信 4.2.0 / build 270390 / pid 12875）：

```
(void *) $0 = 0x000000009c859070          # dlopen 返回非空
{"pid":12875,"version":"4.2.0","build":"270390","active":false,"windows":6}
```

注意三件事：

1. **dlopen 同名文件会复用已加载映像**，新代码不会生效。脚本每次复制成
   `libwxagent_<时间戳>.dylib` 再注入。
2. **重复注入会把老进程带走**（实测第 4 次注入后进程直接退出，crashpad 无记录）。
   现在 `constructor` 里先连 socket 发一次 ping，活着就休眠，只有
   `WXAGENT_TAKEOVER=1` 才接管。刚验证：第二次注入进程存活、ping 仍由老实例应答。
3. 注入只是"进了进程"，**不代表会话已就绪**：微信停在扫码窗口时进程里没有
   `ChatInputView` 实例（`op=scan` 的 `count` 为 0），扫码进主界面后才有。

## 9. 部署（已实现）

```bash
make agent                      # → build/wxagent.dylib（arm64，ad-hoc 签名）
make probe                      # 静态自校验：不注入也能确认 Send 槽定位

make agent-install              # ditto 复制 → ~/Applications/WeChat-wxr.app → 重签
#   只加两个 entitlement：disable-library-validation、get-task-allow
#   代价：签名变了，微信钥匙串条目可能失效 → 需要重新扫码登录

# 先 ⌘Q 退出正在跑的微信（否则两份实例会抢同一份数据）
make agent-run                  # DYLD_INSERT_LIBRARIES=build/wxagent.dylib 启动副本

wxr agent ping                  # {"pid":…,"version":"4.2.0",…}
wxr agent status                # object_ready=true 表示已经拿到实例 + 输入框
wxr send --chat 文件传输助手 --text "wxr selftest"
```

注入方式说明：
- 必须用**副本**。原版 `/Applications/WeChat.app` 是 hardened runtime + library validation，
  `DYLD_INSERT_LIBRARIES` 会被 dyld 直接拒绝。
- 重签只加 `disable-library-validation`；**不要**去改微信原有 entitlements（改错会启动即崩）。
- `tools/agent-run.sh` 会先检查有没有残留副本进程，避免重复注入。

> 抓主密钥的 `wxhook.dylib` 可以并进同一个 `DYLD_INSERT_LIBRARIES`（用冒号分隔），
> 一次重启同时拿密钥和发送通道。

---

## 10. 版本适配

| 变化 | 检测 | 处理 |
|---|---|---|
| 小版本升级（4.2.x） | `locate` 用 className 比对，不依赖偏移 | 自动适配，无需改代码 |
| Qt 大版本（对象布局变） | `d_ptr->q_ptr == self` 校验失败 | 返回 `code=6`，拒绝发送并提示复标 |
| `Send` 签名变化 | `data` 表里找不到 `Send` 或 `argc` 不符 | 返回 `code=4`，回落键盘路径 |
| dylib 加固 | `ping` 无响应 | 前端显示「未注入」 |

版本指纹：`ping` 返回 `version`（`CFBundleShortVersionString`）、`build`（`CFBundleVersion`）、`uuid`（`LC_UUID`）。**发错版本比不发送更糟**，因此校验失败一律拒绝。

---

## 11. 验收标准

- [ ] `wxr agent ping` → `ok:true`，pid 与 `/usr/bin/pgrep -x WeChat` 一致
- [ ] `wxr agent status` → `object_ready:true`，`input_class` 非空
- [ ] `wxr send --to 文件传输助手 "wxr selftest"` → `ok:true, via:slot`，手机端/另一账号收到
- [ ] 微信在后台（浏览器前台）时同样成功 —— 证明未依赖焦点
- [ ] 发送后 `cleared:true`，DB 出现 `mine=1` 的新行
- [ ] 连续 20 次发送无错序、无重复
- [ ] 故意改错 `action=99` → 返回 `code=4` 且**没有**发出消息
- [ ] 杀掉注入副本、用原版启动 → `/api/send` 返回「未注入」而不是假装成功

---

## 12. 风险与边界

1. **账号风险**：非官方调用可能触发客户端异常检测；本方案只做「一次人工点击=一次发送」的等价操作，不做批量/频率放大。
2. **稳定性**：依赖 Qt 对象布局这一公开事实，非内存 hack；但仍是未文档化内部接口，升级可能失效——用 `code=6` 显式失败兜底。
3. **法律/协议**：仅限本机、本账号、本人授权的自动化；不分发、不代运营。
