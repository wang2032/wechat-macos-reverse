# 编译说明

环境：macOS（Apple Silicon），Xcode Command Line Tools，`brew install sqlcipher openssl@3`。

## wxq / wxdec / wxsql（C，SQLCipher）

静态链接（推荐，产物可单独分发，不依赖 brew 里的 dylib）：

```bash
mkdir -p build
cc -O2 -o build/wxq tools/wxq.c \
  "$(brew --prefix sqlcipher)/lib/libsqlcipher.a" \
  "$(brew --prefix openssl@3)/lib/libcrypto.a" \
  -framework Security -framework CoreFoundation -lz

# 校验：只剩系统框架依赖
otool -L build/wxq
```

动态链接：

```bash
cc -O2 -I"$(brew --prefix sqlcipher)/include" -o build/wxq tools/wxq.c \
   -L"$(brew --prefix sqlcipher)/lib" -lsqlcipher
```

注意：`sqlite3_key()` 不在公开头文件里，源码顶部手写了声明：

```c
int sqlite3_key(sqlite3 *db, const void *pKey, int nKey);
```

## wxhook.dylib（注入库，抓密钥）

```bash
cc -O2 -dynamiclib -arch arm64e -o wxhook.dylib tools/wxhook_dylib.c -framework CoreFoundation
codesign -f -s - wxhook.dylib
```

`-arch arm64e` 是必须的：微信主程序是 arm64e，arm64 的 dylib 会被 dyld 拒绝
（`terminating because inserted dylib ... (have 'arm64', need 'arm64e')`）。

## 改签一份微信

```bash
cp -cR /Applications/WeChat.app ./WeChatHook.app
codesign -f -s - --entitlements docs/entitlements.wx.plist WeChatHook.app/Contents/MacOS/WeChat
codesign -dv --entitlements :- WeChatHook.app/Contents/MacOS/WeChat   # 应显示 flags=0x2(adhoc)
```

`entitlements.wx.plist` 需要包含微信原有的全部 entitlements（app-sandbox、application-groups、
network、temporary-exception 等，用 `codesign -d --entitlements :- /Applications/WeChat.app`
导出后改），再**追加**：

- `com.apple.security.cs.disable-library-validation` = true
- `com.apple.security.cs.allow-dyld-environment-variables` = true

重签时不要加 `--options runtime`，否则 hardened runtime 会挡 DYLD 注入。

## 发送 agent（4.2）

```bash
make agent            # build/wxagent.dylib（arm64，ad-hoc 签名）
make probe            # 静态自校验：读 wechat.dylib 验证 Send 槽定位，不连微信
make agent-install    # 复制 + 重签一份到 ~/Applications/WeChat-wxr.app
make agent-run        # 带 DYLD_INSERT_LIBRARIES 启动副本
wxr agent ping        # 起来之后自检
```

dylib 只用 `disable-library-validation` + `get-task-allow`（见 `tools/wxagent.entitlements`），
不碰微信原有 entitlements；重签后登录态可能失效，需要重新扫码。

## 其他小工具

```bash
cc -O2 -o memgrep tools/memgrep.c      && codesign -f -s - --entitlements docs/entitlements.devtool.plist memgrep
cc -O2 -o scan_keys tools/scan_keys.c  && codesign -f -s - --entitlements docs/entitlements.devtool.plist scan_keys
```

`entitlements.devtool.plist` 只要两个键：

```xml
<key>com.apple.security.cs.debugger</key><true/>
<key>com.apple.security.get-task-allow</key><true/>
```

（SIP 关闭时，自签 + 这两个 entitlement 就能 `task_for_pid` / `ptrace(PT_ATTACH)`，
不需要 root。SIP 开启时这条不成立。）

## Python 侧

```bash
python3 -m pip install --user zstandard     # 可选；脚本里有 ctypes 直连 libzstd 的兜底
```

`wxr ask --ask` 需要一个大模型 API（默认 DeepSeek：`DEEPSEEK_API_KEY`），
不配也能用，只是没有 AI 总结。
