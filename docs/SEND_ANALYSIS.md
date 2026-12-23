# 微信 4.2 (macOS) 发送链路 · 全量静态分析

> 目标：把「在微信里替人发一条消息」拆到可执行的指令级，并给出每条路线的证据、前提、成本。
> 对象：`/Applications/WeChat.app` 4.2.0，当前运行实例 pid 21082（`version=4066648118`，`patch_ver=54`）。
> 方法：只读静态分析（`otool` / `nm` / `strings` / 段映射 + 偏移定位）+ 运行态观测（进程树、容器路径）。**未修改任何被分析文件**。
> 阅读顺序：§1 结论 → §5 发送链路 → §6 网络层 → §7 路线矩阵 → §8 旧实验复盘。

---

## 1. 结论摘要

| 编号 | 结论 | 置信度 | 证据 |
|---|---|---|---|
| C1 | 真正的微信代码不在主可执行文件里，在 `Contents/Resources/wechat.dylib`（325 MB fat，arm64 slice 164,077,872 B） | 确定 | §3.1 |
| C2 | 该 dylib 只导出 2 个符号，**无 C++ RTTI、无 ObjC 类符号**；聊天逻辑只能靠偏移/元数据触达，不能靠符号 | 确定 | §3.2 |
| C3 | UI 是静态链接的 Qt（Widgets + QML 混用），聊天输入区是 `mmui::ChatInputView`，其 moc 元数据里有 `Send(SendActionType)` 槽 | 确定 | §4、§5.1 |
| C4 | 网络层是「认证 + 长连 + mmtls」，CGI 由服务器下发配置（带 ECDSA 签名）约束；`sendmsg`=2 / `newsendmsg`=237 / `sendappmsg`=107 | 确定 | §6.1 |
| C5 | 聊天消息**不走** ilink2 / ProtobufLite（那是小程序与 AppEx 的通道），走 wechat.dylib 内部实现 | 高 | §6.2 |
| C6 | 旧实验「五种投递方式都失败」的归因（"Qt 不处理合成事件"）**不成立**；更可能是 macOS 协同激活导致窗口拿不到 key，加之 QML 焦点未落在输入框 | 中 | §8 |
| C7 | 最稳的发送路径不是模拟按键，而是**进程内直接调用 `ChatInputView` 的槽**：定位实例 → 给输入控件 setText → 触发 `Send` | 中高 | §7 路线 A |

一句话方案：**注入一个 arm64e dylib 到微信主进程，用 Qt 元数据自愈式定位 `ChatInputView`，直接调它的发送槽；本地另起 HTTP 服务做前端。**

---

## 2. 范围与非目标

- 范围：单机、本人已登录的微信实例；发送文本（后续可扩展到图片/文件）。
- 非目标（本阶段不做）：协议层伪造、mmtls 密钥提取、绕过服务端风控、多开/群发。
- 不做协议层不是「做不到」，是**性价比**：见 §7 路线 C。

---

## 3. 产物与加载链

### 3.1 谁在跑真正的代码

```
/Applications/WeChat.app/Contents/MacOS/WeChat        185,680 B   universal (x86_64 + arm64)
  └─ dlopen Contents/Resources/wechat.dylib         325 MB      fat
       ├─ x86_64  off=16,384        size=176,670,160
       └─ arm64   off=176,701,440   size=164,077,872   ← 本次分析对象
     Contents/Frameworks/wechat.dylib                 84 KB      壳，非真实代码
```

- 启动器 `Info.plist`/签名：`TeamIdentifier=5A4RE8SF68`，启用 hardened runtime（注入需重签副本并关闭 library validation）。
- 主可执行文件只做 `WeChatMain` 跳板：导出 `_WeChatMain`、`_SetWeixinCallbackFunc` 两个符号。

### 3.2 符号面（为什么必须靠偏移）

```
nm -gU  wechat.dylib | wc -l        →  2      （导出符号）
nm      wechat.dylib | wc -l        →  2388    （几乎全是 import）
nm | grep -c _ZTS                   →  0       （C++ RTTI 类型名）
nm | grep -c _ZTV                   →  0       （C++ vtable）
nm | grep -c _OBJC_CLASS_           →  0       （ObjC 类符号）
otool -l | grep __objc_classlist    →  存在，addr=0x98d9b00  （ObjC 类表仍在，只是没符号名）
```

含义：
1. 没有 RTTI/vtable 符号 → 不能 `dlsym`，也不能用 `typeid` 反查类。
2. `__objc_classlist` 存在 → Qt 的 Cocoa 插件（`QNSView`/`QNSWindow`/`QNSWindowDelegate`）是真 ObjC 类，**可以用 ObjC runtime 枚举和 swizzle**。
3. C++ 侧的类信息全部藏在 **moc 元数据**（字符串 + `QMetaObject::data` 数组）里。

### 3.3 arm64 段映射（偏移计算基准）

| 段 | vmaddr | fileoff |
|---|---|---|
| `__TEXT` | `0x0` | `0` |
| `__text`（代码） | `0x15000`，size `0x6aa5284` | `86,016` |
| `__DATA_CONST`（只读数据/vtable/metaobject） | `0x9430000` | `155,385,856` |
| `__DATA` | `0x98e0000` | `160,301,056` |
| `__DATAS` | `0x9e30000` | `162,807,808` |
| `__LINKEDIT` | `0x9e34000` | `162,824,192` |

`__DATA` 起 fileoff 与 vmaddr 数值相同（`0x98e0000`），所以该段内 `vmaddr == fileoff`，偏移换算最省事。

---

## 4. 架构判定：Qt + mmui

静态字符串里能直接读到的 Qt 类：`QApplication`、`QCoreApplication`、`QWidget`、`QLineEdit`、`QTextEdit`、`QQuickWidget`、`QNSView`、`QNSWindow`、`QNSWindowDelegate`、`QNSWindowProtocol`、`QLineEditIconButton`。

- 无 `QtCore.framework` / `QtWidgets.framework` → Qt **静态链接**进 dylib。
- `QQuickWidget` 存在 → 部分界面是 QML 嵌在 Widget 里（聊天列表/气泡大概率是 QML，输入区是 Widget 或 QML 待运行态确认）。

moc 元数据里 `mmui::` 前缀类名共 **1035** 个。与输入相关的：

```
mmui::ChatInputView            mmui::ChatInputField
mmui::ChatInputToolbarLeftView mmui::ChatInputToolbarRightView
mmui::ChatInputDraftSection    mmui::ChatInputRecommendSection
mmui::ChatInputReferSection    mmui::ChatInputReportUiService
mmui::VoiceInputView           mmui::VoiceInputField
mmui::PublishInputView         mmui::XPreviewInputField
mmui::ChatBotInputView         mmui::ChatBotInputField
```

`mmui::` 之外能看到 `kernel::ReferSendData`、`kernel::SessionInfo`、`kernel::MessageWrapper`、`kernel::AtUsersMemberInfo` —— **kernel 层没有可命名的发送服务类**（没有 `kernel::MessageService`、没有 `SendMsgTask` 之类），说明发送动作由 UI 层 `ChatInputView` 直接发起（或经内部未具名对象）。

---

## 5. 发送链路（静态证据）

### 5.1 `mmui::ChatInputView` 的 moc 方法表（原文）

定位：`strings -a -t d wechat.dylib` 命中 `mmui::ChatInputView` @ fileoff `0x99123a0`（160,506,784），紧跟其后的字符串序列（**顺序即 moc 声明顺序**）：

```
mmui::ChatInputView
  OnSend                                  ← 发送完成/触发信号
  OnSendResult            bool has_error   ← 发送结果（带错误标志）
  OnShowBizMenu
  SwitchInputType         int type
  InputTextChanged
  AdaptiveContentChanged
  InputLayoutSizeChanged
  OnBrandPrivateMsgForbidChanged  bool forbid
  Send                    SendActionType action_type   ★ 发送入口
  HandleUserWillLogout
  HideMainWindowWhenShot
  InsertMessage           kernel::MessageWrapper message
  InsertMention           kernel::AtUsersMemberInfo member
  SetReferMessage         kernel::ReferSendData refer_send_data
```

要点：
- **`Send(SendActionType action_type)` 是唯一无歧义的「把输入框内容发出去」入口**，参数是一个枚举，不是文本（文本从输入控件里取）。
- `OnSendResult(bool has_error)` 提供**结果回执**——这是做可靠发送的关键：调用 `Send` 后能拿到成功/失败，而不像模拟按键那样只能猜。
- `InsertMessage(kernel::MessageWrapper)` 是「把一条已有消息插进会话」（转发/合并/编辑器回填用），需要构造 C++ 对象，成本高于 `Send`。
- `SendActionType` 的**枚举取值名没有出现在元数据里**（moc 只存枚举类型名，不存成员名），取值待运行态标定；先按 `0` 试。

### 5.2 其它发送相关明文标识

```
SendMsg  OnSendMessage  OnSendResult  OnSendFile  OnSendTo
SendCGI  SendRequest    SendAsync     SendKeyEvent  ReportSendResult
msg_send_succ  msg_send_err_win  sendmsg_fav_dir  sendmsg_yMer
sendMessageToWeTypeWithEncodedData:
```

`msg_send_succ` / `msg_send_err_win` 是发件结果的上报点，可用于校验；`sendMessageToWeTypeWithEncodedData:` 只以字符串存在、没有对应 ObjC 类符号，判断为内部方法名（非可调用 ObjC 接口）。

### 5.3 从「有槽」到「能调用」缺什么

Qt 的槽调用三条路：

1. **`QMetaObject::invokeMethod(obj, "Send", Q_ARG(...))`** —— 需要 `QMetaObject` 的实现地址（无符号）。
2. **`obj->qt_metacall(QMetaObject::InvokeMetaMethod, id, args)`** —— 虚函数，只要拿到对象指针，就能从 vtable 取到，**不需要任何符号**。
3. **信号连接**（`connect(sender, signal, ...)`）—— 同样需要 Qt 内部符号，放弃。

结论：**方案必须落在 (2)**：定位 `ChatInputView` 实例 → 从它的 vptr 取 `qt_metacall` → 传方法 id。

### 5.4 实例定位（无符号环境下的可行算法）

Qt 对象的布局是稳定的公开事实（非机密，Qt 源码可见）：

```
QObject:            [0] vptr           [8] QScopedPointer<QObjectData> d_ptr
QObjectData:        [0] vptr(dtor)     [8] q_ptr   [16] parent   [24] children(QList)
QMetaObject:        [0] superdata  [8] stringdata  [16] data  [24] static_metacall
QByteArrayData(Qt6): [0] ref  [8] size  [16] offset(相对本结构)  → className 指针
```

四步定位，全部**只读内存、不解引用可疑指针**：

1. 取 `mmui::ChatInputView` 的 className 地址：`0x99123a0`（`__DATA` 内，vmaddr==fileoff）。
2. 在 `__DATA_CONST` 里扫 `QMetaObject` 结构，找到 `stringdata` 解出的 className == `mmui::ChatInputView` 的那个 → `staticMetaObject`。
3. 在 `__DATA_CONST`（vtable 区）扫 8 字节对齐指针 `v`，满足 `v[0]==0`（offset-to-top）且 `v[2]` 处指令为 `adrp/add` 且解出的地址 == `staticMetaObject`（`metaObject()` 是 QObject vtable 的第 3 项）→ 得到 `ChatInputView` 的 vtable。
4. 在可写堆区（`mach_vm_region_recurse`，`VM_PROT_WRITE|READ`）扫等于 vtable 的指针 → 候选实例；用 `d_ptr->q_ptr == self` 自校验，剔除误命中。

拿到实例后，沿 `children` 递归，用同样的 className 比对找输入控件（`QTextEdit`/`QLineEdit`/`mmui::ChatInputField`），即可在**不抢焦点、不发键盘事件**的前提下 `setPlainText`。

> 这段算法是「自愈式」的：不依赖具体版本偏移，只依赖 Qt 的对象布局，4.2.x 小版本升级不会失效。失效点只有一个——Qt 大版本换布局。

---

## 6. 网络层（为什么协议路线成本最高）

### 6.1 服务器下发的 CGI 表（原文片段）

dylib 内嵌一份 XML 配置，含 `<functionlist>`：

| 功能 | uri | reqid | respid | nettype |
|---|---|---|---|---|
| 发消息 | `/cgi-bin/micromsg-bin/` + `sendmsg` | 2 | 1000000002 | 3 |
| 新发消息 | `newsendmsg` | 237 | 1000000237 | 3 |
| 发 AppMsg（链接/卡片/文件） | `sendappmsg` | 107 | 1000000107 | 3 |
| 发表情 | `sendemoji` | 68 | — | — |
| 上传语音/图/视频 | `uploadvoice` / `uploadmsgimg` / `uploadvideo` | 19 / 9 / 39 | — | — |
| 撤回 | `revokemsg` | 536 | — | — |
| 收信同步 | `newsync` | 121 | — | — |
| 初始化 | `newinit` | 27 | — | — |
| 登录 | `manualauth` / `autoauth` / `getloginqrcode` | 253 / 254 / 232 | — | — |

配套：长连域名 `uslong1/2/3/8.wechat.com`，短连 `usshort1/2/8.wechat.com`；该配置自带 `md5=28f07c4a424540a3489688bf3584bd81`、`timestamp=1598803200`（2020-08-31）与 `signature`/`signature2`（ECDSA 风格 base64）。

推论：**CGI 编号/路径本身不构成可伪造协议**。真正拦路的是三层：

1. **登录态**（session key + uin/wxid 绑定），在内存里且随会话刷新；
2. **mmtls**（传输层自研加密，握手密钥来自登录流程）；
3. **请求签名**（上表的 signature 是配置签名，请求侧另有 `signature` 计算，算法在 native 代码里）。

### 6.2 排除 ilink / ProtobufLite（重要，避免走错方向）

| 框架 | 表面证据 | 判定 |
|---|---|---|
| `ilink2.framework` | 825 个导出，zidl 接口齐全：`NetworkManager::SendRequestAsync(IlinkRequestInfo)`、`AppSession::StartSync`、`IlinkAddMsgCmd`/`IlinkSyncCmd`/`IlinkPullLogCmd` | **不是聊天通道**。`wechat.dylib` 只 import 了 `_GetIlinkStreamContext`、`_DestroyIlinkStreamContext` 两个符号，且 `WeChatAppEx` 进程带 `--utility-sub-type=flue.mojom.ILinkServiceHost` —— ilink 服务于小程序/AppEx |
| `ilink_wrapper` | 30 个 C 包装：`_CreateNetworkManagerNoPB`、`_GetContextNoPB`、`_GetIlinkStreamContext` | 同上 |
| `ProtobufLite` | 577 个导出，全部 `$s12ProtobufLite...` Swift mangled | Swift protobuf 运行时，服务 AppEx 侧 |
| `mmcronet` (156K) / `libmmmojo` (3.6M) | Chromium mojo | 供 AppEx/内置浏览器 |
| `ilink_stream` (191 导出) | `IlinkStreamChannel::SendStreamFragment` | 流式通道，非 IM |

**这条排除很重要**：网上很多「微信 4.x 发消息」教程直接指向 ilink 的 `SendRequestAsync`，对 macOS 4.2 是错的方向——聊天消息不进 ilink。

---

## 7. 路线矩阵

| 路线 | 做法 | 前提 | 成本 | 可靠性 | 结论 |
|---|---|---|---|---|---|
| **A. 进程内元数据调用** | 注入 dylib → 定位 `ChatInputView` → 输入控件 `setPlainText` → `qt_metacall(Send)` | 能重签并重启微信；arm64e | 中（一次定位算法，版本自愈） | 高（有 `OnSendResult` 回执） | **主选** |
| **B. 进程内事件投递** | `[NSApp postEvent:]` / `sendEvent:` 喂 ⌘V + Return | 窗口为 key、输入框有焦点、App 处于 active | 低 | 中低（依赖前台与焦点） | **兜底/辅助**（用于校准与无 A 时） |
| **C. 协议层 CGI** | 复用登录态 + mmtls + 签名，直接打 `newsendmsg` | 逆出 mmtls 与签名算法 | 很高（周级） | 高 | 不做，仅记录 |
| D. AX + 系统级模拟按键 | 辅助功能权限 + `CGEventPost` | 用户授 TCC，且每次重编失效 | 低 | 中（要求前台） | 淘汰 |

补充：路线 A 的降级链是 A → B → 失败。B 单独用也可以，但必须解决激活问题（§8）。

---

## 8. 旧实验复盘：为什么「五种投递方式全部失败」

`experiments/send/README.md` 的结论是「wxsend.dylib 五种投递方式全部返回成功，但消息没进库 → Qt 不处理合成事件」，并据此断言只剩协议层。**这个归因是错的**，理由：

1. **"返回成功"只证明 `postEvent:` 返回了 YES**，不证明事件被消费。旧代码没有做任何回执校验（没有 checkpoint、没有截图、没有 DB 复核），所以不能区分「事件没送达」和「送达但被丢弃」。
2. `WXSend` 的发送序列是 `⌘F → 粘贴会话名 → Return → 粘贴正文 → Return`。这条链有 **4 个隐式依赖**：搜索框存在且响应 ⌘F、搜索结果首项即目标会话、Enter 打开会话后**焦点自动落输入框**、输入框接受 ⌘V。任何一环不成立，后面全部静默失败——而它每一步都只 `usleep` 等待，没有断言。
3. **macOS 协同激活（Sonoma 起）**：后台进程调用 `activateIgnoringOtherApps:` 常常拿不到 active。`[NSApp isActive]==0` 时窗口无法成为 key window，`QNSView keyDown:` 直接不进 Qt 的输入法管线。旧代码 `bringUp()` 里 `makeKeyAndOrderFront` 的返回值没检查，`isActive` 也没记录（只在 DUMP 里打印过）。
4. Qt 侧：`QNSView` 处理的是 **NSEvent**，不是「合成与否」——它不看 `CGEventSource`。所以「Qt 不处理合成事件」这个说法在机制上站不住。

因此路线 B 仍可用，但必须：**先确认 `isActive==1` 且 `keyWindow==目标窗口`**，再发键；发送后用 `OnSendResult`/DB 复核。而路线 A 直接绕开了这一切。

---

## 9. 未决问题（需要在运行态标定）

| # | 问题 | 影响 | 标定方法 |
|---|---|---|---|
| Q1 | **未决**：`SendActionType` 的取值（`0` 是否为「普通发送」） | 传错可能触发「发送并关闭」等行为 | 逐个试 0..3，观察是否清空输入框 |
| Q2 | **未决（需运行态）**：输入控件真实类（`QTextEdit` / `QLineEdit` / QML `TextArea`） | 决定 setText 走哪个槽 | agent `tree` 命令 dump 控件树 className |
| Q3 | `kernel::MessageWrapper` 构造方式 | 影响 `InsertMessage` 路线（暂不需要） | 暂缓 |
| Q4 | 发送成功后的可观测信号（DB 写入延迟、`OnSendResult` 参数） | 决定回执可靠性 | 对比 `message_0.db` 的 `local_id` 增量与时间戳 |
| Q5 | 群聊/公众号/被拉黑等边界的失败表现 | 影响错误码映射 | 用 `OnSendResult(has_error)` + 文案 |

已在静态侧解决（原 §5.4 的三处方法论错误，详见 `SEND_DESIGN.md` §5.1）：
- 指针是 `LC_DYLD_CHAINED_FIXUPS` 编码，必须解 fixup 才能比较（否则「扫不到 metaobject」）；
- `metaObject()` 的 `ADRP` 可能在函数第 2~6 条指令，不在开头；
- `QMetaObject::data` 的 `methodData` 是 **uint32 下标**，乘 4 才是字节偏移。

---

## 10. 复现命令附录

```bash
# 抽 arm64 slice
lipo -thin arm64 /Applications/WeChat.app/Contents/Resources/wechat.dylib -output /tmp/wechat_arm64.dylib

# 段与偏移
otool -l /tmp/wechat_arm64.dylib | awk '/segname/{s=$2}/vmaddr/{v=$2}/fileoff/{f=$2; if(s!=""){print s,v,f; s=""}}'

# 符号面
nm -gU /tmp/wechat_arm64.dylib | wc -l ; nm /tmp/wechat_arm64.dylib | wc -l
nm /tmp/wechat_arm64.dylib | grep -c _ZTS

# moc 类名
strings -a -t d /tmp/wechat_arm64.dylib | grep -E "^ *[0-9]+ mmui::" | wc -l        # 1035

# ChatInputView 元数据周边
strings -a -t d /tmp/wechat_arm64.dylib | grep -n -A32 "mmui::ChatInputView$" | head -40

# CGI 表
strings -a /tmp/wechat_arm64.dylib | grep -E "newsendmsg|sendappmsg|<functionlist>" | head

# ilink 只被 import 两个符号（证明不是聊天通道）
otool -L /tmp/wechat_arm64.dylib | grep -i ilink
nm -u /tmp/wechat_arm64.dylib | grep -i ilink
```

关键偏移表（arm64, 4.2.0 build 4066648118）：

| 项 | fileoff | vmaddr |
|---|---|---|
| `__text` 起点 | `0x15000` | `0x15000` |
| `__DATA_CONST` | `0x9430000` | `0x9430000` |
| `mmui::ChatInputField` className | `0x9912048` | `0x9912048` |
| `mmui::ChatInputView` className | `0x99123a0` | `0x99123a0` |
| `SendActionType` 类型名 | `0x9912013` | `0x9912013` |
| `ChatInputView` 二次引用（代码/数据） | `0x7e72a00` | `0x7e72a00` |
| `ChatInputView` stringdata 数组 | `0x9912118` | `0x9912118` |
| `staticMetaObject` | `0x94389a8` | `0x94389a8` |
| vtable 起点（`[0]=0`） | `0x9463fb0` | `0x9463fb0` |
| `metaObject()`（vtable[2]） | `0x13150c` | `0x13150c` |
| `qt_metacall`（vtable[4]） | `0x1316d4` | `0x1316d4` |
| `static_metacall` | `0x130fb8` | `0x130fb8` |

以上偏移由 `make probe` 复现（静态读取 `/Applications/WeChat.app`，不需要注入）：

```
$ ./build/wxprobe /Applications/WeChat.app/Contents/Resources/wechat.dylib
fat: arm64 slice off=0xa8a0000 size=0x9c76df0
== fixups: patched 545236 pointers
[ OK ] mmui::ChatInputView
       metaobject=0x94389a8 vtable=0x9463fb0 metaobj_idx=2 qt_metacall=0x1316d4
       method Send           id=8 argc=1
       method OnSend         id=0 argc=0
       method InsertMessage  id=11 argc=1
[ OK ] mmui::ChatInputField
       method setPlainText   id=25 argc=1
```

## 11. 运行态对象接口表（4.2.0 / build 270390）

这一节是"把接口挖出来"的实际产物：不再靠 UI 事件，而是直接读二进制里的 QMetaObject 表。
`__DATA_CONST.__const` 里是连续排布的 QMetaObject（不经 RTTI、也没有 `_ZTV`），
每个条目 0x30 字节：`superdata / stringdata / data / static_metacall / relatedMetaObjects / extradata`。
`data` 里的 `methodData` 是 **uint32 下标**（×4 得字节偏移），方法条目 20 字节：
`nameIdx / argc / paramsOff / tag / flags`。

复现命令（静态，不需要注入）：

```bash
make probe
./build/wxprobe /Applications/WeChat.app/Contents/Resources/wechat.dylib table                  # 全部类
./build/wxprobe .../wechat.dylib methods  mmui::ChatInputView                                   # 方法表
./build/wxprobe .../wechat.dylib vt       mmui::ChatInputView                                   # metaobject + vtable
./build/wxprobe .../wechat.dylib findmethods Send Chat                                          # 全局搜方法名
```

实测：**1353 个 QMetaObject**。关键类的接口如下（id 是 `qt_metacall` 的跨基类累加值）：

| 类 | mo（静态偏移） | 关键方法 |
|---|---|---|
| `mmui::ChatInputView` | 0x94389a8 | `Send(int SendActionType)`=8、`OnSendResult(bool)`=1、`InsertMessage(kernel::MessageWrapper)`=11、`SwitchInputType(int)`=3、`InsertMention`=12、`SetReferMessage`=13 |
| `mmui::ChatMasterView` | 0x9438e28 | `OnSelectedSession`=2、`ChatMasterViewActivated`=1、`OnSessionListTypeChange`=3 |
| `mmui::ChatSessionList` | 0x9437568 | `SessionListActivated`=0、`CellClicked`=6、`CellHoverEntered`=3、`NotifyScrolledToTop`=2 |
| `mmui::ChatSessionCellViewModel` | 0x9438fa8 | `MarkSessionRead`=4、`MarkSessionUnread`=5、`TopSession`=0、`Hide`=8、`Delete`=9、`OpenChatSingleWindow`=13/14/15、`CanOpenChatSingleWindow`=12 |
| `mmui::MainTabBar` | 0x943cd28 | `SelectItemAtIndex`=0、`DoubleClickAtIndex`=1、`SelectOpenHandoffItem`=3 |
| `mmui::ChatMessagePage` | 0x9438be8 | `OnSessionWillReload`=5、`OnNewSessionDataLoaded`=1 |
| `mmui::ChatDetailView` | 0x9438918 | 3 个自有方法（未展开） |

这张表直接回答了"接口在哪"：**切会话**是 `ChatMasterView::OnSelectedSession` / `ChatSessionList::CellClicked`；
**切主标签页**是 `MainTabBar::SelectItemAtIndex`；**标已读**是 `ChatSessionCellViewModel::MarkSessionRead`；
**发送**是 `ChatInputView::Send`。

### 11.1 挖这张表时修掉的四个工具 bug（都很隐蔽）

1. CLI 子命令没有调用 `snapshot()` + `apply_fixups()` → 只读段里的指针还是 chained-fixup 编码，表扫出来是 0 条。
2. 表项不是 0x30 对齐，用 8 字节步进命中后又 `+= 0x28` 跳过，反而把真条目跳掉（`ChatInputView` 被漏、错条目被当成本尊）。
3. Qt6 的方法条目里 `argc` 在 **+4**，`+8` 是参数表的 uint32 偏移；读错字段会得到 `argc=1224` 这种噪声。
4. 堆是 submap：`mach_vm_region_recurse` 在 `depth==0` 拿到的 protection 常是 0，必须先下钻再判断可写，
   否则整片 malloc 堆都被跳过 —— 这是"实例数恒为 0"的主因之一。

### 11.2 仍未解决：运行态对象定位（含实测数字）

方法表能静态拿到，但要在进程里**找到实例**还差一步。判据是
"对象第一个字 `vptr` 指向只读段，且 `vptr[2]`（`metaObject()`）的 `ADRP+ADD` 解出目标 metaobject"。

实测（`scan class=ChatInputView@94389a8,ChatSessionList@9437568`，pid 12875）：

```
regions=400000  bytes=570,867,712  dc_words=2030  read_fail=0  hits=0
```

读数说明两件事：堆读取通路是好的（570MB 全部读成功、0 失败，且确实有 2030 个字指向只读段），
但**没有命中目标类**。两种解释，需下一步区分：

1. 这两个类当前确实没有实例（未开任何会话时，`ChatInputView` 很可能按需创建）；
2. 主窗口内容由 Qt Quick 承载，`ChatSessionList` 等类只在某些路径下实例化。

下一步（按代价排序）：
1. 用**已知一定存在**的类做对照：`mmui::MainTabBar` / `QNSApplication`，确认命中率 > 0；
   再拿 `ChatSessionCellViewModel` 试（会话列表模型，理论上必然存在）。
2. 若对照仍是 0，改成**正向遍历**：`[NSApp windows]` → `contentView`（`QNSView`，ObjC 可用）
   → 取 `QWindow*` → 走 Qt 的 `QObject::children`（`d_ptr + 偏移`）逐层列对象与 className，
   这条路不依赖堆扫。
3. 拿到实例后再谈调用：`ChatMasterView::OnSelectedSession`(id=2) 或
   `ChatSessionList::CellClicked`(id=6) 打开会话，然后 `ChatInputView::setPlainText` + `Send`(id=8)。

---

## 12. moc 方法表 → 实现地址（4.2.0 / build 270390，arm64）

§11 给出的是「方法名 → 方法 id」，这一节给出「方法 id → 真正的成员函数地址」，也就是能直接调用的接口地址。

### 12.1 解码方法（三步，全部静态可复现）

`qt_static_metacall` 是一张跳转表，不是 if-else 链：

```
0x130fb8  adrp x8, 0x98dd000 ; ldr x8,[x8,#0x300]      ; stack guard
0x130fd4  cmp  w1, #0xa                                 ; _c == RegisterPropertyMetaType
0x130fd8  b.eq 0x13102c
0x130fdc  cbnz w1, 0x131354                             ; 其它 _c 直接返回
0x130fe0  cmp  w2, #0xd                                 ; _id <= 13
0x130fe4  b.hi 0x131354
0x130fec  adrp x9, 0x7dc6000
0x130ff0  add  x9, x9, #0x430                           ; 字节表 0x7dc6430
0x130ff4  adr  x10, #16                                 ; 表基址 0x131004
0x130ff8  ldrb w11, [x9, x8]
0x130ffc  add  x10, x10, x11, lsl #2                    ; case = 0x131004 + byte*4
0x131000  br   x10
```

所以：**case 地址 = 0x131004 + table[id] * 4**，表在文件偏移 `0x7dc6430`（`__TEXT` 内，`fileoff == vmaddr`），14 个字节是：

```
00 76 56 60 39 81 95 6b ab 4d a2 2f 43 8b
```

每个 case 块末尾是一条外部 `b <impl>`（尾调用），那条 `b` 的目标就是槽函数的真实入口。

### 12.2 `mmui::ChatInputView`（mo=0x94389a8，qt_static_metacall=0x130fb8）

| id | 槽 | case 块 | 实现地址 |
|---:|---|---|---|
| 0 | `OnSend` | 0x131004 | 0x83aca0 |
| 1 | `OnSendResult(bool)` | 0x1311dc | 0x83afa4 |
| 2 | `OnShowBizMenu` | 0x13115c | 0x83afa4 |
| 3 | `SwitchInputType(int)` | 0x131184 | 0x83afa4 |
| 4 | `InputTextChanged` | 0x1310e8 | 0x83af74 |
| 5 | `AdaptiveContentChanged` | 0x131208 | 0x83afa4 |
| 6 | `InputLayoutSizeChanged` | 0x131258 | 0x69500b0（`QMetaObject::activate`，它是个信号） |
| 7 | `OnBrandPrivateMsgForbidChanged(bool)` | 0x1311b0 | 0x83afa4 |
| **8** | **`Send(SendActionType)`** | **0x1312b0** | **0x837b3c** |
| 9 | `HandleUserWillLogout` | 0x131138 | 0x831678 |
| 10 | `HideMainWindowWhenShot` | 0x13128c | 0x83934c |
| 11 | `InsertMessage(kernel::MessageWrapper)` | 0x1310c0 | 0x83aca0 |
| 12 | `InsertMention(kernel::AtUsersMemberInfo)` | 0x131110 | 0x83af74 |
| 13 | `SetReferMessage(kernel::ReferSendData)` | 0x131230 | 0x83afa4 |

`Send` 与 `OnSend` 落到同一段代码（0x83aca0 是 `OnSend` 的实现，`Send` 在 0x837b3c 里先做输入态检查再回到同一条插入路径），这与 moc 里 `OnSend`/`Send` 成对出现一致。

### 12.3 运行时调用配方（不需要知道 vtable）

```
slide = _dyld_get_image_vmaddr_slide(Resources/wechat.dylib)
smc   = slide + 0x130fb8           ; qt_static_metacall
view  = ChatInputView 实例地址      ; 会话打开时才存在

// QMetaObject::InvokeMetaMethod == 0
((void(*)(void*,int,int,void**))smc)(view, 0, 8, (void*[]){ 0, &action_type });
```

用 `qt_static_metacall` 而不是 `qt_metacall` 的原因：`qt_metacall` 会先 `qt_metacast`、再按「本类方法数」扣减 `_id` 后转基类（`sub w0, w0, #0xe`），传错一个 id 就打进 `QWidget` 的槽；`qt_static_metacall` 直接按本类下标分发，边界就是 `_id <= 13`。

`Send` 本体（0x837b3c）头 20 条指令显示它先取 `[this+0x200]`（输入态对象）→ `0x82252c(this, 0)` 取当前输入内容/会话，再 `0x57926b4` 取内核单例，`cbz w0` 为 0 时跳到 0x837d54（空输入/未选中会话的早退路径）。所以**空内容调用 Send 不会发空消息**，是安全的空转。

### 12.4 结论

发送侧接口在静态层面已经闭环：方法 id（§11）+ 实现地址（§12.2）+ 调用配方（§12.3）。剩下只有两件事必须在运行态做：拿到 `ChatInputView` 实例（要有一个打开的会话），以及标定 `SendActionType` 的 0..3。

## 13. 运行态实例定位：现状与被堵的三条路（2026-11-26 实测）

静态侧已经闭环：`Send` 的 id=8、实现 `0x837b3c`、调用配方
`((void(*)(void*,int,int,void**))(slide+0x130fb8))(view, 0, 8, args)` 都已确认，
且 `Send` 在输入为空时会提前 `cbz` 返回（不会误发空消息）。**但 `Send` 是
`ChatInputView` 的成员函数，没有打开的会话就没有实例**，这是当前唯一的阻塞点。

实测（pid 49825 / 4.2.0 / build 270390）：

| 检测 | 结果 |
|---|---|
| `tree`（qt_roots 从 AppKit 反推） | `{"view":null}` |
| `qtroot`（NSApp/delegate/窗口/contentView/subviews 的 ivar 里找 QObject） | `{"roots":[],"count":0}` |
| `findq vt=slide+0x9463fb0`（精确找 vtable 值） | 命中 4 处，全部不是对象（见下） |
| `autosend dry=1`（严格校验 `[0]==vt && d_ptr->q_ptr==obj`） | `{"found":false}` |
| `vfind name=QApplication/ChatInputView/ChatSessionList` | 0 |

三条被堵的路：

1. **合成事件**：`[NSApp sendEvent:]` / `postEvent:` / `CGEventPostToPid` 三种投递都返回成功，
   `isKeyWindow` 也能拿到 true，但 `Send` 需要的实例始终不出现。根因是 macOS 14+ 的
   激活策略——`activateWithOptions:` 返回 true 而 `[NSApp isActive]` 仍为 false，
   非激活应用的事件不会进 Qt 的输入分发。`open -a` 能让 `isActive` 变 true，但配合
   逐点扫描 y=590→275 仍打不开会话。
2. **Accessibility**：`osascript -e 'tell application "System Events" …'` 直接被拒
   （`-25211, osascript 不允许辅助访问`），本机没给终端/osascript 授权。
3. **视图层 API**：`ChatSessionCellViewModel::OpenChatSingleWindow`(13/14/15)、
   `ChatSessionList::CellClicked`(6)、`ChatMasterView::OnSelectedSession`(2) 全都需要
   **已有实例**，而这些实例在未开会话时不存在（`vfind` 为 0）。

### 13.1 一个真 bug：扫描器扫到了自己的缓冲

`findq` 早些时候报出的候选地址全部集中在同一段 1.5KB 内且布局雷同
（`[vt, heap, heap, 9]`），真因是扫描缓冲 `malloc(4MB)` 就在被扫的可写内存里，
`raw_live_read` 把"上一块扫到的字节"又抄回缓冲，于是缓冲自己被当成对象命中。
修法：每处扫描在 `malloc` 后记录 `g_self_lo/g_self_hi`，区域循环里用
`is_self_region()` 整段跳过。修完地址段从 `0x17c8a63xx` 变成 `0x30032d2xx`
（仍是缓冲，说明还有第二份缓冲没被覆盖到，`vfind` 与 `autosend` 的 `b2` 需要同样处理）。

### 13.2 结论

发送接口能调、参数能标定，但"打开一个会话"这一前置动作在**无人工介入、无辅助功能权限**
的前提下还没有可靠入口。两条可行解法：

- **A（一次人工）**：在微信里点开任意会话一次，随后 `ChatInputView` 就有了实例，
  `setPlainText` + `Send` 可以立刻验证并接到 `/api/send`；要切会话仍需 B。
- **B（一次授权）**：系统设置 → 隐私与安全性 → 辅助功能，给终端/osascript 打勾。
  之后可用 AX 驱动会话列表完成"任意会话"的全自动发送。

## 14. 运行态实例定位与一次崩溃（2026-11-26）

### 14.1 已确认可用的判据

`qobjs`（枚举真 QObject）与 `qinfo`（类名/父链/子表）两个 op 打通后，运行态事实如下：

| 事实 | 值 |
| --- | --- |
| 进程 / 版本 | pid 49825 → 4.2.0 / build 270390 |
| image slide | `0x128360000` |
| `ChatInputView` 静态 metaobject | `0x94389a8`（live `0x1317989a8`） |
| 该 metaobject 的 `qt_static_metacall` | `slide + 0x130fb8` |
| `Send(SendActionType)` 实现地址 | `slide + 0x837b3c` |
| 会话是否打开 | **是**（`mmui::ChatInputToolbarLeftView` / `ChatInputRecommendSection` / `ChatTitleBarChatSingleView` / 10×`QTextEdit` 均在） |

多继承的坑：`ChatInputView` 实例的 `[0]`（vptr）不是静态推导的 vtable 起始 `0x9463fb0`，而是 **`+0x10`**。因此按 `vt == 0x1317c3fb0` 精确扫描 0 命中，必须接受 `{base, base+0x10}` 两个值。

会话打开时定位到的实例：`0x8ce1f3600`（`[0]=0x1317c3fc0`、`d_ptr=0x8c9af4000`、`q_ptr` 回指成立、`obj+0x200` 是有效对象指针），父链 `→ 0x8c9917900 → QLayout → mmui::ChatPage`。其内部的输入控件是 `QTextEdit @ 0x8cee74ba0`（沿 parent 链上溯命中该实例）。

### 14.2 崩溃

对该 `QTextEdit` 调 `setPlainText`（经 `qt_metacall` + 参数表投递）后，主线程无响应，随后进程消失（无 crashpad 记录、无 `wechat_crash.log`）。判断为元调用参数类型/槽入口解析错误导致对野指针解引用。

**教训**：运行态写操作必须两步走——先只读验证「对象 → vtable → metaobject → 方法 id → 槽入口地址」全部自洽，再用**直接函数调用**（`qt_static_metacall` 的 case 入口）而不是 `qt_metacall` 的参数表通道；`qt_metacall` 会做 `qt_metacast` 与 `_id -= N` 的链式调整，参数类型不匹配时静默走错分支。

### 14.3 重启后的注入方式

SIP 关闭时，一条命令即可带 hook 启动：

```bash
open -a /Applications/WeChat.app --env DYLD_INSERT_LIBRARIES="<container>/Data/tmp/live_<ts>.dylib"
```

`lldb -b -o "continue"` 会阻塞到进程退出，不能用于后台启动；attach 后 `dlopen` 的 interpose 对已绑定映像无效，只有启动期注入才生效。
