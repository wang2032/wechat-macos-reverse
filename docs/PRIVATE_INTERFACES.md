# 微信 macOS 4.2.2 闭源二进制底层接口提取报告

> 分析对象：`/Applications/WeChat.app/Contents/Resources/wechat.dylib`（WeChat for macOS **4.2.2**，fat binary 中 `arm64` slice：`off=0x8e58000`，`size=0x92406f0`）。
> 分析方式：只读静态反汇编与元数据解析（`radare2`、`otool`、`nm`、`build/wxprobe`），未修改任何被分析二进制。
> 前置文档：[`docs/REVERSE_ENGINEERING.md`](REVERSE_ENGINEERING.md)（4.2.0 本地库与密钥）、[`docs/SEND_ANALYSIS.md`](SEND_ANALYSIS.md)（4.2.0 UI 发送链路）。

---

## 1. 二进制布局与符号面（4.2.2 arm64 slice）

| 段 / 区域 | vmaddr | fileoff（相对 arm64 slice） | 说明 |
|---|---:|---:|---|
| `__TEXT` | `0x0000000` | `0x0000000` | 代码起点 `__text = 0x15000`（size `0x6a6f184`），`__stubs = 0x6a84184`（size `0x5280`） |
| `__DATA_CONST` | `0x8914000` | `0x8914000` | `QMetaObject` 表（共 **1428** 个）与 C++ vtable，指针经 `LC_DYLD_CHAINED_FIXUPS` 编码 |
| `__DATA` | `0x8e40000` | `0x8e40000` | 可写全局指针、单例（`AccountContext` 等）、Qt `stringdata` |
| `__LINKEDIT` | `0x911c000` | `0x90bc000` | chained fixups 等链接元数据 |

- 在 `__TEXT`、`__DATA_CONST`、`__DATA` 中，相对 arm64 slice 满足 `vmaddr == fileoff`；换算为原始 fat 文件偏移为 `0x8e58000 + va`。
- C++ RTTI（`_ZTS` / `_ZTV`）与大部分 ObjC 类符号已被剥离，但保留了：
  1. **1428 个 Qt `QMetaObject`**（位于 `__DATA_CONST.__const`，含 `mmui::` 业务类与 Qt 基类）；
  2. **35 个 ObjC 类/协议元数据**（`otool -arch arm64 -ov` 可枚举）；
  3. **C++20 协程 / 服务日志名与 `xlogger` 调用点**（如 `CoSendTextMessage`、`CoGetAllMessageSessionList`、`CoGetContactListByCgi`、`CoGetAvailableImage`，以及 `.dat` V2 魔法头 `\x07\x08V2\x08\x07`）。

---

## 2. 非 UI 核心服务定位器（Core Service Hub）

反汇编 `Co*` 协程实现后，可确认微信 4.2.2 底层业务完全不依赖 Qt UI，而是通过统一的三级服务定位链获取 C++ 核心服务单例（`std::shared_ptr<T>`）：

```
全局单例 *(uint64_t*)(0x90ec5a0)           ──► MMContext / WeChatCore
   └─ 0x3f5d318 (GetAccountCtx)            调用 vtable[13] (+0x68) → shared_ptr<AccountContext>
         └─ 0x3e73bb8 (GetServiceHub)      读取 [AccountContext + 0x28] → shared_ptr<ServiceHub>
               └─ 0x3e53a70 (GetService_fast) / 0x3e52d90 (GetService_create)
                     传入 (ServiceHub*, &service_tag) → shared_ptr<具体业务 Service>
```

在 `__text` 中共扫描到 **127 个** 基于 `0x3e53a70` 的服务 Getter 包装函数。按调用引用频次及调用方字符串交叉引用识别出的核心服务如下：

| Getter VA | Service Tag VA | `__text` 引用数 | 推测服务职责（交叉引用证据） |
|---|---|---:|---|
| `0x24e45ac` | `0x8bd34f8` | 425 | **MessageManager / ChatService**（`get_messages_around_failed: MessageManager not available`、`File message send failed`、`image not exist`） |
| `0x22703f0` | `0x8bbd6f8` | 375 | **Contact / Session 元信息服务**（`chat_id`、`displayName`、`group_display_name`） |
| `0x25537a8` | `0x8bd74e0` | 264 | **MessageDBService**（被 `CoGetAllMessageSessionList` `0x2d43c08` 直接调用） |
| `0x234bcb4` | `0x8bc5308` | 261 | **FavoriteService**（`AddFav failed`、`Failed to compute source_id for upload matching`） |
| `0x232ef8c` | `0x8bc3fb8` | 171 | **Timeline / SNS 服务**（`Begin RefreshFirstPageData`、`GetNextPageData`、`UpdateRemoteDatasToLocal`） |
| `0x22fc8b0` | `0x8bc1f00` | 111 | **Search / FTS 联系人与群搜索服务**（`matched_keyword`、`matched_members`、`remark`） |
| `0x232b2d0` | `0x8bc3d78` | 106 | **CDN / MediaDownloadService**（`DownloadImageUrl`、`RealDownload`、`authkey:`） |
| `0x22568cc` | `0x8bbc5b0` | 88 | **SendMsgService**（`0x36d5468` 获取后直接调 `0x24c7c40` → `CoSendTextMessage`） |
| `0x24e0708` | `0x8bd33d8` | 80 | **Emoticon / 富媒体消息构造服务**（`aeskey`、`encrypturl`、`headHDImgUrl`、`Unsupported message type`） |

---

## 3. 消息发送底层私有接口（UI 层 + 非 UI 内核层）

### 3.1 非 UI 内核发送链（可脱离打开会话窗口）

从异步任务构造器 `0x36d4acc` → 派发闭包 `0x36d5468` → 核心封装 `0x24c7c40` → 协程 `CoSendTextMessage` (`0x24cb184`) 向下反汇编得到的完整 C++ 调用链与结构体布局：

#### 1) 入口链（按偏移即可在进程内直接调用，均位于 `wechat.dylib` `__text`）

```cpp
// 所有地址均需加上运行态 slide = _dyld_get_image_vmaddr_slide(wechat_dylib)

struct SharedPtr { void* ptr; void* ctrl; }; // libc++ std::shared_ptr<T> (16 字节)

// ① 获取 AccountContext（vtable[13] @ +0x68）
// 对应 0x3f5d318: 读取 *(uint64_t*)(slide + 0x90ec5a0) 并调 vtable[13]
using GetAccountCtxFn = void (*)(SharedPtr* out); // x8 返回

// ② 获取 ServiceHub（读取 [AccountContext + 0x28]）
// 对应 0x3e73bb8
using GetServiceHubFn = void (*)(void* account_ctx, SharedPtr* out);

// ③ 获取 SendMsgService（tag = slide + 0x8bbc5b0，内部调 0x3e53a70）
// 对应 0x22568cc
using GetSendMsgServiceFn = void (*)(void* service_hub, SharedPtr* out);
```

#### 2) 请求体 `SendTextAsyncReq` 内存布局（`0x36d4acc` 入参 `x0`，总长 `0xc8` 字节）

从 `0x36d4b20`（拷贝构造）与 `0x36d473c`（析构）及 `0x36d5468`（解包投递）逐字段确认：

```cpp
struct SendTextAsyncReq {
    uint64_t _reserved0;      // +0x00
    int32_t  scene_or_type;   // +0x08  (传递给 session_ref +0x00)
    uint8_t  flag_c;          // +0x0c  (传递给 session_ref +0x04)
    uint8_t  _pad0[3];        // +0x0d
    std::string chat_id;      // +0x10..+0x27 (24B libc++ SSO; 经 0x24d1f60 在 service+0xb40 中解析 wxid)
    uint64_t extra_flag;      // +0x28  (低位 bool + 高位 int32 -> session_ref +0x20/+0x24)
    std::string text;         // +0x30..+0x47 (24B libc++ SSO; 发送文本正文)
    uint8_t  at_and_ext[0x60];// +0x48..+0xa7 (at_users vector + 附加字段; 无需 @ 时全 0)
    std::string ext_str;      // +0xa8..+0xbf (24B libc++ SSO; 附加标识串, 可空)
    uint8_t  tail_flag;       // +0xc0
    uint8_t  _pad1[7];        // +0xc1..+0xc7
}; // sizeof == 0xc8

// 异步投递入口（内部调 0x3e4f6a4 将 0x36d5468 闭包投递至主线程/工作队列执行）
using SendTextAsyncFn = void (*)(const SendTextAsyncReq* req, const void* callback); // 0x36d4acc
```

#### 3) 核心发送函数 `0x24c7c40` 与底层发送入口 `CoSendTextMessage` (`0x24cb184`)（经 IDA 9.3 Hex-Rays 核对）

```cpp
// ① SendText 封装入口（VA = 0x24c7c40）
// x1 为 40 字节 ChatSessionKey，在 SendMsgService+0xb40 查出真实 username 后调 CoSendTextMessage
struct ChatSessionKey {
    uint32_t kind;       // +0x00
    uint8_t  flag;       // +0x04
    uint8_t  _pad[3];    // +0x05
    std::string id;      // +0x08 (24B libc++ SSO)
    uint64_t extra;      // +0x20
}; // sizeof == 0x28

struct SendExtCtx {
    std::string ext;     // +0x00 (24B)
    bool flag;           // +0x18
};

using SendTextFn = int64_t (*)(
    void* send_msg_service,      // x0: GetSendMsgService().ptr
    const ChatSessionKey* target,// x1: 40B 会话键（经 0x2511f60 在 service+0xb40 解析出 to_user）
    const std::string* text,     // x2: 文本正文 UTF-8
    const void* at_ctx,          // x3: 96B 结构（+0x00 int32 type, +0x08/+0x10 at_users vector begin/end）
    const SendExtCtx* ext_ctx    // x4: 扩展上下文
); // 返回 int64_t local_id

// ② 底层发送直调入口 CoSendTextMessage（VA = 0x24cb184）
// 相比 0x24c7c40，直接接收纯 std::string* to_user（wxid），在 service+0xb90 (0x24caac0 -> 0x251496c) 查会话后
// 调 0x24d0480 构造 TextMsg（生成 cb_<ms> 客户端消息号），再经 0x368a12c / 0x3689aa0 入队发送；无 x8 sret。
struct CoQuoteReq {
    int32_t refer_flag;    // +0x00: 无引用消息时传 -1
    uint32_t _pad;         // +0x04: 0
    std::string quote_str; // +0x08: 引用串（普通文本传空 ""）
}; // sizeof == 0x20

using CoSendTextMessageFn = int64_t (*)(
    void* send_msg_service,      // x0: GetSendMsgService().ptr
    const std::string* to_user,  // x1: 目标 username（"wxid_..." / "filehelper" / "...@chatroom"）
    const std::string* text,     // x2: 文本正文 UTF-8
    const std::string* seq_tag,  // x3: 批号/序号串（如 "1"，写入 TextMsg+0x110）
    const CoQuoteReq* quote,     // x4: 引用结构（{-1, 0, ""} 表示纯文本）
    const std::string* ext       // x5: 扩展串（可空 ""）
); // VA = 0x24cb184，返回值 x0 = local_id（>0 成功，0 失败/会话未找到）
```

- **附件发送协程 `CoSendAttachsMessage`**：`0x24cb4c4`（在 `0x24ca08c` 与 `0x250af98` 被调用；入口检查 `[x1+8] == [x1+0x10]` 附件向量非空）。
- **交互卡片动作协程 `CoSendInteractiveCardAction`**：`0x24d119c` 附近。
- **网络层关联标识**：`StartSendMessageSyncStage`（`0x2c2481c`、`0x2c27000`）、`GetAddSendMessageToDb`（`0x2c249ac`）、`SaveSendMessagesAtOnce`（`0x2bed648`）、`micromsg.SendMsgRequestNew`（`0x3f2b9b8`）。

### 3.2 UI 层发送链（4.2.2 新旧两套输入视图）

4.2.2 同时存在经典版 `mmui::ChatInputView` 与新版 `mmui::RedesignChatInputView`：

| 类名 | `QMetaObject` VA | `qt_static_metacall` | `Send` method id | `Send` 实现地址 | Presenter 偏移 & 下游 Builder |
|---|---:|---:|---:|---:|---|
| `mmui::ChatInputView` | `0x891ef58` | `0x11bca0` | `8` | `0x84fdf0` | `[this+0x278]` → `0x8c4ddc` → `0x8c6374` → `0x8c6740` → `0x6962654` (`invokeMethod`) |
| `mmui::RedesignChatInputView` | `0x891e9b8` | `0x117c6c` | `10` | `0x73bb78` | `[this+0x328]` → `0x7287dc` |
| `mmui::ChatInputField` | `0x891ef28` | `0x11bc20` | —（`setPlainText` id=`27`） | — | — |
| `mmui::RedesignChatInputField` | `0x891e898` | — | `send` id=`0` | — | — |

> 注：在 4.2.2 中，由于无 RTTI 类的 `vtable[1]`（typeinfo）为 `0` 而非指向 `__text`，[`tools/wxagent.mm`](../tools/wxagent.mm) 中 `wxprobe vt` 子命令的 `if (!ti || !in_text(ti)) continue;` 会漏检 `RedesignChatInputView`、`ChatMasterView` 等类，而 `find_class()`（动态路径）与 `qt_static_metacall`（直接读取 `mo + 24`）不受影响。

反汇编 `0x84fdf0`（`ChatInputView::Send(SendActionType)`）与 `0x8c4ddc` 确认：
- `[this + 0x248]` 为输入控件对象，调用 `0x83e8c0` 读取输入内容；
- `[this + 0x278]` 为输入控制器/ViewModel，传入 `x1 = SendActionType`、`x2 = std::string* text` 调用 `0x8c4ddc`；
- `0x8c6740` 构造 `0x2d8` 字节的发送任务对象，调用 `0x1ec12a0` / `0x1ec1934` / `0x1ec1ac0` 填充后，经 `0x6962654`（Qt 元方法派发）触发实际发送。

---

## 4. 会话、联系人与消息查询底层接口

### 4.1 协程查询接口（`Co*`）

| 接口名 | 实现 / XREF 地址 | 关键依赖与用途 |
|---|---|---|
| `CoGetAllMessageSessionList` | `0x2d43c08`（日志 `0x2d43c9c`） | 调 `0x25537a8`（MessageDBService）→ `0x33c3f20` 获取全量会话列表 |
| `CoGetContactListByCgi` | `0x281b184`（日志 `0x281b218`，28 处调用） | 通过 CGI 批量拉取联系人信息 |
| `CoQueryMessageBySvrId` / `List` | `0x2d1e498` / `0x2d10a30` | 按 `msgsvrid` 查询消息 |
| `CoGetAvailableImage` | `0x3a85f14`（调用点 `0x3a85ff8`） | 查询/获取本地可用图片资源 |
| `CoTryHandleMedia` | `0x2fa93a8` 附近 | 媒体消息处理协程 |
| `CoDoSync` | `0x3ea5f88` / `0x3ece2c8` | 触发消息同步 |
| `CoCgiSendRequest` / `Common` | `0x2238630` 等 / `0x21220d4` 等 | 通用底层 CGI 协程发包入口 |

### 4.2 Qt 会话与窗口视图接口

- `mmui::ChatMasterView`（`mo=0x891f3a8`，`metaObject()` 候选 `0x11fc64`）：`OnSelectedSession`（id=2）、`OnSessionListTypeChange`（id=3）
- `mmui::ChatSessionList`（`mo=0x891d728`，`metaObject()` 候选 `0x12034c`）：`SessionListActivated`（id=0）、`CellClicked`（id=6）
- `mmui::ChatSessionCellViewModel`（`mo=0x891f528`，`metaObject()` 候选 `0x120f38`）：`TopSession`(0)、`MarkSessionRead`(4)、`MarkSessionUnread`(5)、`Hide`(8)、`Delete`(9)、`OpenChatSingleWindow`(13/14/15)
- `mmui::ChatSingleWindowService`（`mo=0x8926308`）、`mmui::SearchUniqueChatWindowService`（`mo=0x89265a8`）

---

## 5. 多媒体与 `.dat` 加密图像底层接口

### 5.1 `.dat` V2 图像格式解析、密钥派生与完整解密算法

通过搜索 V2 魔法头 `\x07\x08V2\x08\x07`（位于 `0x769dafe`）并反汇编 `0x42f9ec0`、`0x42fb480`、`0x3e7629c`、`0x3e76440`、`0x3faf400`、`0x3fafc08` 与 `0x51acb10`，已完整还原 4.2.2 的 `.dat` V2 加密与解密逻辑：

1. **V2 文件结构（`0x42f9ec0`，解析后返回头长 `0xf` = 15 字节）**：
   - `[0..5]`：6 字节魔数 `\x07\x08V1\x08\x07` 或 `\x07\x08V2\x08\x07`（`[3]` 经 `0x432a280` 校验为版本 `1` 或 `2`）；
   - `[6..9]`：`uint32_t aes_size`（文件前部 AES 加密区原始明文长度，实际密文长度按 16 字节向上对齐 / PKCS7）；
   - `[10..13]`：`uint32_t xor_size`（文件尾部 1 字节 XOR 加密区长度）；
   - `[14]`：`uint8_t flag`；
   - 中间 `[15 + aes_aligned .. file_size - xor_size]` 段为**未加密明文直通区**。
   - 合法性校验：`(aes_size & ~0xf) + xor_size + 0x1f <= file_size`。

2. **两把密钥的进程内存储与提取位置**：
   - **1 字节 XOR 密钥（`uint8_t xor_key`）**：
     - 入口 `0x42fa3dc` → 调 `GetAccountCtx` (`0x3f5d318`) → **`0x3e7629c`**（`AccountContext::GetDatXorKey`）。
     - `0x3e7629c` 调 `AccountContext->vtable[2]`（`[x0]+0x10`）或读取全局配置得账号标识字节（未就绪时回落到常量）。
   - **16 字节 AES-128 密钥（`aes_key[0..15]`）**：
     - 入口 `0x42fa5cc(mode=2)` → 调 `GetAccountCtx` (`0x3f5d318`) → **`0x3e76440`**（`AccountContext::GetDatAesKey`）。
     - `0x3e76440` 从 **`[AccountContext + 0x228..0x23f]`** 读取 `std::string` 混淆串，并与只读段 `0x7803f90` 处的 **32 字节固定掩码**逐字节异或还原：
       ```text
       dat_aes_key_mask (VA 0x7803f90):
       6c 19 dc b1 9f cb 2d c8 22 7f 33 74 a9 bc a0 a2
       1e 97 09 db a9 fd 06 e3 30 b4 69 00 61 b6 50 ac
       ```
     - 若 `mode == 0/1`（公共/未登录态图），回落到固定默认字符串 `"cfcd208495d565ef66e7dff9f98764da"`（`MD5("0")`）。

3. **解密原语与参数（`0x42fb4fc..0x42fb54c` → `0x3faf400` → `0x51acb10`）**：
   - **AES 段**：调用 `0x51acb10` 取还原后密钥的**前 16 字节**（`0x51acb10` 在 `0x51acb94` 将长度截断至 `min(len, 16)`，并以 `w1 = 0x80` = 128 bit 调 `AES_set_decrypt_key`），采用 **AES-128-ECB + PKCS7 填充**（`0x42fb548` 传 `w2 = 1` 启用 padding，无 IV）解密前部密文；
   - **XOR 段**：调用 `0x3fafc08`（NEON 向量化 1 字节异或），对尾部 `xor_size` 字节逐字节 `^ xor_key`；
   - **拼接结果**：`AES_decrypt(head) || plain_middle || (tail ^ xor_key)` 即为原始图像（或 `WXGF`/`WxAM` 载荷，可继续交给 `wxam_dec_wxam2pic_5` 解码）。

4. **进程内直接提取/调用接口**：
   - 无需自己逆算法，注入态可直接调用 `wechat.dylib` 内的：
     - `uint8_t (*dat_get_xor_key)(void) = slide + 0x42fa3dc;`
     - `void (*dat_get_aes_key)(int mode /*2*/, std::string* out /*x8*/) = slide + 0x42fa5cc;`
     - 以及下节 `MultiMediaDyn.framework` 的 `wxam_dec_wxam2pic_5`。

### 5.2 动态导入的媒体编解码框架接口（`MultiMediaDyn.framework`）

`wechat.dylib` 从 `Contents/Frameworks/MultiMediaDyn.framework` 直接导入并调用以下 C 接口（无需逆向算法，可直接按符号调用或 hook）：

| 导入符号 | `wechat.dylib` Stub | `__text` 调用点 | 用途 |
|---|---:|---:|---|
| `_wxam_dec_isWXGF_5` | `0x6a864f4` | `0x4381978` | 检测数据是否为微信 `WXGF` / `WxAM` 动图/图片格式 |
| `_wxam_dec_wxam2pic_5` | `0x6a86500` | `0x4381acc`、`0x4381b48` | 将 `WxAM` / `WXGF` 解码为标准图片（PNG/JPEG/GIF） |
| `_VoiceOpus_Decode` | `0x6a85d8c` | `0x2ff533c` | 微信语音 Opus 流解码（配套 `_VoiceOpus_Create` / `_VoiceOpus_ParseHeader`） |

---

## 6. 复现命令

```bash
# 1. 运行 wxprobe 校验 4.2.2 SendChain 与全量 QMetaObject
./build/wxprobe "/Applications/WeChat.app/Contents/Resources/wechat.dylib"
./build/wxprobe "/Applications/WeChat.app/Contents/Resources/wechat.dylib" table | wc -l

# 2. 反汇编非 UI 发送服务链（fat offset 0x8e58000 + va）
r2 -q -n -a arm -b 64 -c "s 0x8e58000+0x36d5468; pd 45" "/Applications/WeChat.app/Contents/Resources/wechat.dylib"
r2 -q -n -a arm -b 64 -c "s 0x8e58000+0x24cb184; pd 90" "/Applications/WeChat.app/Contents/Resources/wechat.dylib"

# 3. 反汇编新版 RedesignChatInputView::Send 与 .dat V2 头部解析
r2 -q -n -a arm -b 64 -c "s 0x8e58000+0x73bb78; pd 45" "/Applications/WeChat.app/Contents/Resources/wechat.dylib"
r2 -q -n -a arm -b 64 -c "s 0x8e58000+0x42f9ec0; pd 80" "/Applications/WeChat.app/Contents/Resources/wechat.dylib"

# 4. 查看 MultiMediaDyn.framework 导出媒体编解码接口
nm -gU "/Applications/WeChat.app/Contents/Frameworks/MultiMediaDyn.framework/MultiMediaDyn"
```

---

## 7. 非协程 Raw-PB CGI 分发引擎（`SendCgiCore` + 24+ 私有 CGI 接口）

### 7.1 `SendCgiCore` 底层机制（无需 `zcoro` 协程上下文）

逆向 `AsyncSendRequest`（4.2.2 build `270855` VA `0x3f17328` / `270857` VA `0x3fbaf68`）证实，微信所有业务请求最终均同步入队到 `AccountContext->vt[3]()`（`CgiClient*`）的 **`SendCgiCore`**：

- `CgiClient::SendCgiCore(cgi_client, nullptr, &CgiConfig, &tag, &CgiOpts, &std_fn_cb, task_builder_fn)`
  - `270855` VA：`0x3f17154`｜`270857` VA：`0x3fbad94`
- **自愈动态解析 Chain (`resolve_cgi_engine()`)**：
  1. 扫描 `"AsyncSendRequest"` + `"mm_cgi.h"` 字符串所在 `SendMsg`/`Pat` 包装函数 → 提取 `BL SendCgiCore`。
  2. 解析 `SendCgiCore` 内部第二个 `BL` → `CgiTaskBase_init` (`0x3f1a478` / `0x3fbe0b8`)。
  3. 扫描 `CgiTask` vtable `[2]`/`[3]`（`Req2Buf` / `Buf2Resp`）提取 `AutoBuffer`（`write`/`ptr`/`len`：`0x3f28408`/`0x3f2846c`/`0x3f284ac`）。
  4. 提取 `AccountContext` 裸指针 getter `sub_3F5C4A4` (`0x40000e4`) 与 `GetDeviceId` (`0x3f630fc` / `0x4006d3c`，ARM64 `X8` sret)。
- **`BaseRequest`（Field 1）与 `self_wxid` 内存提取**：
  - `info = ctx->vt[2]()`（`+16`）、`cgi_client = ctx->vt[3]()`（`+24`）、`uin = ctx->vt[4]()`（`+32`）、`self_wxid = *(const std::string*)ctx->vt[5]()`（`+40`）；
  - `client_ver = *(int32_t*)(info + 0x60)`，`dev_type = *(std::string*)(info + 0x88)`，`dev_id = GetDeviceId(info)`（16B）。
- **`RawPbCgiTask` 虚表桥接**：
  - 构造带完整 128 字节 `CgiTaskBase` 头部与自建 16 槽虚表（`Req2Buf` 从 `req_wire` 写入 `AutoBuffer`，`Buf2Resp` 拷出加密解包后的 Protobuf 响应字节）的对象，挂载堆分配 `std::function<void(CgiTask*, int, int)>` 并用 `dispatch_semaphore_t` 同步返回。

### 7.2 已逆向并暴露 HTTP 接口的业务 CGI 清单（共 21 个业务 CGI + 通用 `/api/rawcgi`）

| 分类 | HTTP 接口 | `wechat.dylib` CGI URI | `cmdid` (270855/270857) | 核心 Protobuf Request 结构 |
|---|---|---|---:|---|
| 通用 | `POST /api/rawcgi` | 任意 `/cgi-bin/...` | 动态按 URI 自愈或传参 | `[1:BaseRequest]` + 自定义 Wire Base64 |
| 互动 | `POST /api/pat` | `/cgi-bin/micromsg-bin/sendpat` | `849` | `1:BaseRequest, 2:from, 3:chat, 4:patted, 5:client_msg_id, 6:scene` |
| 撤回 | `POST /api/revoke` | `/cgi-bin/micromsg-bin/batchrevokemsg` / `revokemsg` | `24609` / `594` | `2:from, 3:chat, 4:scene, 5:ts, 6:item{1:svr_id,2:cid,3:ts,4:loc}` |
| 搜友 | `GET/POST /api/contacts/search` | `/cgi-bin/micromsg-bin/searchcontact` | `106` | `1:BaseRequest, 2:SKStr(query), 3:op_code, 5:from_scene` |
| 全量好友列表 | `GET/POST /api/friends` | `/cgi-bin/micromsg-bin/initcontact` | `851` | **无 BaseRequest**：`1:self_wxid, 2:seq_wx, 3:seq_cr`（分页拉全量 `wxid`，可联动 `getcontact`） |
| 底层直发消息 | `POST /api/send` (`via="cgi"` / `core` 回落) | `/cgi-bin/micromsg-bin/newsendmsg` | `522` | **无 BaseRequest**：`1:cnt, 2:item{1:SKStr(to), 2:text, 3:1, 4:ts, 5:cid}` |
| 资料 | `POST /api/contacts/get` | `/cgi-bin/micromsg-bin/getcontact` | `182` | `1:BaseRequest, 2:cnt, 3:SKStr[], 4:tk_cnt, 5:SKStr[], 6:scene, 7:chatroom` |
| 加友/验证 | `POST /api/contacts/verify` | `/cgi-bin/micromsg-bin/verifyuser` | `137` | `2:opcode(1add/2req/3accept/4rej), 3:1, 4:VerifyUser, 5:msg, 6:1, 7:packed scene` |
| 删友/修改 | `POST /api/contacts/delete` / `oplog` | `/cgi-bin/micromsg-bin/oplog` | `681` | **无 BaseRequest**：`1:CmdList{1:1, 2:CmdItem{1:cmd_id(7删友/27改群名/48改群昵称/2改联系人), 2:SKBuf}}` |
| 建群 | `POST /api/chatrooms/create` | `/cgi-bin/micromsg-bin/createchatroom` | `119` | `1:BaseRequest, 2:SKStr(topic), 3:cnt, 4:MemberReq[]` |
| 加人 | `POST /api/chatrooms/members/add` | `/cgi-bin/micromsg-bin/addchatroommember` | `120` | `1:BaseRequest, 2:cnt, 3:MemberReq[], 4:SKStr(room)` |
| 邀请 | `POST /api/chatrooms/members/invite` | `/cgi-bin/micromsg-bin/invitechatroommember` | `610` | `1:BaseRequest, 2:cnt, 3:MemberReq[], 4:SKStr(room), 5:scene, 6:reason` |
| 踢人 | `POST /api/chatrooms/members/delete` | `/cgi-bin/micromsg-bin/delchatroommember` | `179` | `1:BaseRequest, 2:cnt, 3:DelMemberReq[], 4:room, 5:scene` |
| 审批进群 | `POST /api/chatrooms/members/approve` | `/cgi-bin/micromsg-bin/approveaddchatroommember` | `774` | **无 BaseRequest**：`1:room, 2:ticket, 3:inviter, 4:usernames[]` |
| 群公告 | `POST /api/chatrooms/announcement` | `/cgi-bin/micromsg-bin/setchatroomannouncement` | `993` | `1:BaseRequest, 2:room, 3:announcement, 4:flag, 5:xml, 6:is_save` |
| 群详情 | `GET/POST /api/chatrooms/detail` | `/cgi-bin/micromsg-bin/getchatroominfodetail` | `223` | `1:BaseRequest, 2:room` |
| 发朋友圈 | `POST /api/sns/post` | `/cgi-bin/micromsg-bin/mmsnspost` | `209` | `1:BaseRequest, 2:SKBuf(<TimelineObject> XML), 5:privacy, 7:client_id` |
| 点赞/评论 | `POST /api/sns/like` / `comment` | `/cgi-bin/micromsg-bin/mmsnscomment` | `213` | `1:BaseRequest, 2:SnsActionGroup{1:id, 2:pid, 3:SnsAction(type=1赞/2评), 5:cid}` |
| 删赞/删评 | `POST /api/sns/op` | `/cgi-bin/micromsg-bin/mmsnsobjectop` | `218` | `1:BaseRequest, 2:1, 3:SnsObjectOp{1:id, 2:op(1删/2私密/3公开/4删评/5取消赞), 3:ext}` |
| 朋友圈流 | `GET/POST /api/sns/timeline` / `userpage` / `detail` | `mmsnstimeline` / `mmsnsuserpage` / `mmsnsobjectdetail` | `211` / `212` / `210` | 分页游标 `max_id` / `username` / `sns_id` |
| 视频号 | `POST /api/finder/call` | `finderinit` / `findersync` / `finderuserpagepreview` | `3930` / `3565` / `6611` | `BaseRequest` + `FinderBaseRequest{1:userver}` + 业务参数 |
| 公众号文章 | `POST /api/biz/appmsg` | `/cgi-bin/mmbiz-bin/batchgetappmsg` | `2594` | `1:BaseRequest, 2:url[], 6:scene, 7:subscene` |

### 7.3 转账与红包 CGI（仅静态协议边界记录，不实现自动支付绕过）

从 `__cstring` 内置路由表（VA `0x772d606`–`0x773690e` 等）提取到微信支付域独立路由（`short.pay.weixin.qq.com` / `short.snspay.wechatpay.cn`）：
- 转账与收款：`/cgi-bin/mmpay-bin/transferplaceorder`（reqid `616`）、`transferoperation`（`614`）、`transferquery`（`613`）、`transferresendmsg`（`611`）；
- 红包：`/cgi-bin/mmpay-bin/hongbao`、`receivewxhb`、`openwxhb`、`qrydetailwxhb`、`qrylistwxhb`（`627`）、`sharewxhb`；
- 支付密码与令牌校验：`/cgi-bin/mmpay-bin/tenpay/checkpwd`（`360`）、`authen`（`407`）、`verify`（`417`）、`getpaypwdtoken`（`411`）、`gendigitalcert`（`378`）。

> 安全边界说明：资金交易链路强依赖设备安全证书（`digitalcert`）、用户实时交互支付密码/TouchID 签权令牌（`paypwdtoken`）与风控上行签名；本项目**仅静态记录**上述 URI 与路由信息，不提供、不封装任何绕过支付密码或自动资金划转的能力。
