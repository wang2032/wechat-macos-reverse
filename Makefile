# 常用命令都收在这里；不使用 make 也能逐条拷出来跑。
#
#   make tools     编译 C 工具到 build/（wxq / wxdec / wxsql / wxhook.dylib）
#   make agent     编译发送 agent（build/wxagent.dylib）
#   make probe     静态自校验：不连微信，验证 Send 槽定位
#   make agent-install  复制并重签一份微信到 ~/Applications/WeChat-wxr.app
#   make agent-run      带 dylib 启动那份副本
#   make serve-send     收发与协议服务 :8779（SEND_PORT= / PORT= 可改）
#   make serve-web      历史助手 Web 服务 :8777（WEB_PORT= 可改）
#   make serve-mcp      WeChat MCP HTTP 服务 :8780（MCP_PORT= 可改；默认 stdio 用 ./wxr mcp）
#   make app            构建 macOS 桌面端（build/HermesWX.app）
#   make app-run        构建并启动 macOS 桌面端
#   make test      跑冒烟测试（不需要微信在跑）
#   make fmt       粗略格式化检查（可选）
#   make clean     清掉 build/ work/ out/ export/

PY      ?= python3
CC      ?= cc
SQLC    ?= /opt/homebrew/opt/sqlcipher
OPENSSL ?= /opt/homebrew/opt/openssl@3
BUILD   ?= build

TOOL_LIBS := $(SQLC)/lib/libsqlcipher.a $(OPENSSL)/lib/libcrypto.a
CFLAGS    := -O2 -I$(SQLC)/include -I$(OPENSSL)/include
LDFLAGS   := -framework Security -framework CoreFoundation -lz

.PHONY: all tools agent agent-install agent-run serve-send serve-web serve-mcp app app-run probe test clean dist fmt

all: tools agent

tools: $(BUILD)/wxq $(BUILD)/wxdec $(BUILD)/wxsql $(BUILD)/wxhook.dylib $(BUILD)/wxagent.dylib

# 发送 agent：注入微信后开 AF_UNIX，直接调 mmui::ChatInputView 的槽
# 架构跟 wechat.dylib 一致（arm64）；不需要 entitlements，只需要 ad-hoc 重签
$(BUILD)/wxagent.dylib: tools/wxagent.mm | $(BUILD)
	$(CC) -O2 -arch arm64 -dynamiclib -fobjc-arc -o $@ $< \
		-framework Cocoa -framework Foundation -lc++
	@codesign -f -s - $@ && echo "signed: $@"

# 静态自校验：不注入、不连微信，直接读 wechat.dylib 验证定位算法
$(BUILD)/wxprobe: tools/wxagent.mm | $(BUILD)
	$(CC) -O2 -DWXAGENT_CLI -fobjc-arc -o $@ $< -framework Cocoa -framework Foundation -lc++

hook: build/wxhook.dylib

build/wxhook.dylib: tools/wxhook_dylib.c | build
	$(CC) -arch arm64 -dynamiclib -O2 -framework CoreFoundation -o $@ $<
	codesign -f -s - $@

agent: $(BUILD)/wxagent.dylib

# 复制 + 重签一份微信（不改 /Applications 里的原版）
inject: agent
	./tools/agent-inject.sh

agent-install: $(BUILD)/wxagent.dylib
	./tools/agent-install.sh

# 带 dylib 启动副本（先退出正在跑的微信）
agent-run: $(BUILD)/wxagent.dylib
	./tools/agent-run.sh

# 收发与协议服务：控制台 + HTTP/SSE/Webhook（默认 8779，免 DB 密钥）
serve-send:
	PYTHONPATH=src $(PY) -m wxr.sendapi --port $(or $(SEND_PORT),$(PORT),8779)

# 历史助手 Web 服务：三栏聊天记录 + 搜索 + AI 总结/草稿（默认 8777，需 wxr init）
serve-web:
	PYTHONPATH=src $(PY) -m wxr.web.server --port $(or $(WEB_PORT),8777)

# WeChat MCP Server（HTTP JSON-RPC 模式，默认 8780，桥接 8779）
serve-mcp:
	PYTHONPATH=src $(PY) -m wxr.mcp --http --port $(or $(MCP_PORT),8780)

# macOS 桌面端（SwiftUI + MenuBarExtra + WKWebView）
app:
	./macos-app/scripts/build-app.sh $(BUILD)/HermesWX.app

app-run: app
	open $(BUILD)/HermesWX.app

probe: $(BUILD)/wxprobe
	./$(BUILD)/wxprobe "/Applications/WeChat.app/Contents/Resources/wechat.dylib"

$(BUILD):
	@mkdir -p $@

# 只读查询（静态链接，拷到别的机器也能跑）
$(BUILD)/wxq: tools/wxq.c | $(BUILD)
	$(CC) $(CFLAGS) -o $@ $< $(TOOL_LIBS) $(LDFLAGS)

# 整库解密
$(BUILD)/wxdec: tools/wxdec.c | $(BUILD)
	$(CC) $(CFLAGS) -o $@ $< $(TOOL_LIBS) $(LDFLAGS)

# 小工具：跑一条 SQL 看结果（调试用）
$(BUILD)/wxsql: tools/wxsql.c | $(BUILD)
	$(CC) $(CFLAGS) -o $@ $< $(TOOL_LIBS) $(LDFLAGS)

# 抓钥 dylib：微信主程序是 arm64e，必须同架构
$(BUILD)/wxhook.dylib: tools/wxhook_dylib.c | $(BUILD)
	$(CC) -O2 -arch arm64e -dynamiclib -o $@ $< -framework CoreFoundation
	@codesign -f -s - $@ && echo "signed: $@"

test:
	PYTHONPATH=src $(PY) -m unittest discover -s tests -q

fmt:
	PYTHONPATH=src $(PY) -m compileall -q src

clean:
	rm -rf $(BUILD) work out export data .pytest_cache
	find . -name __pycache__ -type d -prune -exec rm -rf {} +

# 打一个可移植的插件包（DSH 用）
dist: 
	cd plugins/dsh && npm pack --pack-destination ../../dist
