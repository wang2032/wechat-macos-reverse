#!/usr/bin/env python3
"""WeChat MCP Server（完全解耦：仅通过 HTTP 调用 wxr sendapi :8779，不直接碰微信进程或 SQLite）。

支持两种传输模式：
  1) stdio（默认，标准 MCP JSON-RPC 2.0，适合 Hermes / Claude Code / Cursor / OpenClaw）
     ./wxr mcp
     ./wxr mcp --profile readonly
     ./wxr mcp --allow-chats "filehelper,123456@chatroom"

  2) HTTP JSON-RPC（可选，适合独立后端或容器跨进程直连）
     ./wxr mcp --http --port 8780

  3) 打印客户端接入配置模板：
     ./wxr mcp --print-config
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import traceback
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


PROFILES = {
    "readonly": 1,
    "assistant": 2,
    "full": 3,
}


class McpConfig:
    def __init__(
        self,
        base_url: str = "http://127.0.0.1:8779",
        token: str = "",
        profile: str = "assistant",
        allow_chats: list[str] | None = None,
        dry_send: bool = False,
        timeout: float = 25.0,
    ):
        self.base_url = base_url.rstrip("/")
        self.token = token
        if profile not in PROFILES:
            raise ValueError(f"无效 profile: {profile}（可选: readonly / assistant / full）")
        self.profile = profile
        self.allow_chats = [c.strip() for c in (allow_chats or []) if c.strip()]
        self.dry_send = dry_send
        self.timeout = timeout


class HttpBridgeError(Exception):
    def __init__(self, status: int, detail: Any):
        self.status = status
        self.detail = detail
        super().__init__(f"HTTP {status}: {detail}")


def _http_call(
    cfg: McpConfig,
    method: str,
    path: str,
    query: dict[str, Any] | None = None,
    body: dict[str, Any] | None = None,
) -> dict[str, Any]:
    url = cfg.base_url + path
    if query:
        clean = {k: str(v) for k, v in query.items() if v is not None and str(v) != ""}
        if clean:
            url += ("&" if "?" in url else "?") + urllib.parse.urlencode(clean)
    headers = {"Accept": "application/json"}
    if cfg.token:
        headers["X-WXR-Token"] = cfg.token
    data = None
    if method != "GET" and body is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=cfg.timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            return json.loads(raw) if raw else {"ok": True}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        try:
            detail = json.loads(raw)
        except Exception:
            detail = raw or str(e)
        raise HttpBridgeError(int(e.code), detail) from e
    except Exception as e:
        raise HttpBridgeError(0, f"无法连接 {cfg.base_url}: {e}") from e


def _check_allowlist(cfg: McpConfig, target: str):
    if not cfg.allow_chats:
        return
    t = (target or "").strip()
    if t not in cfg.allow_chats:
        raise ValueError(
            f"目标会话 '{t}' 不在 MCP 允许白名单 (--allow-chats) 中：{cfg.allow_chats}"
        )


# ── Tool Definitions ──────────────────────────────────────────────────────

TOOLS: list[dict[str, Any]] = [
    {
        "name": "wx_status",
        "min_profile": "readonly",
        "description": "检查本机微信客户端、wxagent 注入引擎、当前登录 wxid 及 newsync 实时监听状态。",
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "install_sync": {
                    "type": "boolean",
                    "description": "是否在检查时自动确保挂载 newsync 实时拦截 Hook（默认 true）",
                    "default": True,
                }
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_find_contact",
        "min_profile": "readonly",
        "description": (
            "查找联系人、群聊或公众号。source='online' 免密钥在线查好友/已存群并支持模糊搜索；"
            "source='db' 查本地全量 contact.db（含未保存通讯录的群，需 wxr init）；"
            "source='stranger' 按微信号/手机号精确搜陌生人。"
        ),
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "source": {"type": "string", "enum": ["online", "db", "stranger"], "default": "online"},
                "q": {"type": "string", "description": "搜索关键词（备注/昵称/群名/wxid；stranger 模式为微信号或手机号）"},
                "kind": {
                    "type": "string",
                    "description": "类别过滤：online 模式支持 all/friend/chatroom/official；db 模式支持 person/group/official",
                    "default": "all",
                },
                "limit": {"type": "integer", "default": 50},
                "refresh": {"type": "boolean", "description": "online 模式下是否强刷缓存", "default": False},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_list_chats",
        "min_profile": "readonly",
        "description": "获取最近会话列表（按最后消息时间倒序，含未读数与摘要，需 wxr init 密钥）。",
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "default": 50},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_read_messages",
        "min_profile": "readonly",
        "description": (
            "读取指定会话历史消息或跨会话全文关键词搜索（需 wxr init 密钥）。"
            "传入 q 时走关键词搜索；否则按 chat 读取最近消息并支持 before 游标翻页。"
        ),
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "chat": {"type": "string", "description": "会话 wxid、群ID（...@chatroom）、备注名或群名"},
                "q": {"type": "string", "description": "可选：正文搜索关键词（传入时执行全文搜索）"},
                "limit": {"type": "integer", "default": 20},
                "before": {"type": "integer", "description": "翻上一页的 local_id 游标（next_before）"},
                "days": {"type": "number", "description": "搜索时间窗（天），默认 30", "default": 30},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_recent_events",
        "min_profile": "readonly",
        "description": "免 SQLite 密钥非阻塞拉取 wxagent newsync 内存环形队列中的最新实时消息事件（含 new_msg_id）。",
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "since": {"type": "integer", "description": "仅拉取 seq 大于此值的事件（0 表示从队列头开始）", "default": 0},
                "limit": {"type": "integer", "default": 30},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_chatroom_detail",
        "min_profile": "readonly",
        "description": "获取群聊详情与群公告正文（免密钥）。",
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "chatroom": {"type": "string", "description": "群 ID（...@chatroom）或群名"},
            },
            "required": ["chatroom"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_sns_read",
        "min_profile": "readonly",
        "description": "读取朋友圈信息流（timeline）、指定用户相册（userpage）或单条动态详情（detail）（免密钥）。",
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {"type": "string", "enum": ["timeline", "userpage", "detail"], "default": "timeline"},
                "username": {"type": "string", "description": "userpage 模式必填：目标 wxid"},
                "id": {"type": "integer", "description": "detail 模式必填：64 位朋友圈 id"},
                "max_id": {"type": "integer", "description": "timeline/userpage 翻页游标", "default": 0},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_decode_media",
        "min_profile": "readonly",
        "description": (
            "解密或定位微信图片/语音/视频附件：支持 .dat (V1/V2/XOR)、WXGF→PNG/JPEG/GIF、"
            "#!SILK_V3 / #!OPUS_RAW_V1 语音→WAV（可按 svr_id 查 media_*.db）、以及按 md5 定位视频 .mp4 与文件。"
            "action 支持 decode / inspect / lookup / keys。"
        ),
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["decode", "inspect", "lookup", "keys"], "default": "decode"},
                "path": {"type": "string", "description": "本地媒体路径（支持绝对路径或相对 msg/... 路径）"},
                "md5": {"type": "string", "description": "可选：按媒体 MD5 查 hardlink.db 定位图片/视频/文件"},
                "svr_id": {"type": "integer", "description": "可选：语音消息 64 位 svr_id（自动从 media_*.db 提取 SILK 解码）"},
                "kind": {"type": "string", "enum": ["image", "video", "file"], "description": "按 md5 查找时可选限定类别"},
                "data_b64": {"type": "string", "description": "可选：直接传入 Base64 媒体数据"},
                "xor_key": {"type": "string", "description": "可选：手动指定 1 字节 XOR 密钥（如 ed）"},
                "aes_key": {"type": "string", "description": "可选：手动指定 .dat V2 AES 密钥"},
                "return_b64": {"type": "boolean", "description": "是否在响应里附带 output_b64", "default": False},
                "refresh": {"type": "boolean", "description": "action='keys' 时是否向 live wxagent 强刷密钥", "default": False},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_send_text",
        "min_profile": "assistant",
        "description": "发送文本消息给好友、群聊或 filehelper（免密钥直调内核）。建议先对未知目标或敏感场景传 dry=true。",
        "annotations": {"readOnlyHint": False, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "chat": {"type": "string", "description": "目标 wxid、群 ID（...@chatroom）、filehelper 或备注/群名"},
                "text": {"type": "string", "description": "发送文本正文"},
                "via": {"type": "string", "enum": ["core", "cgi", "auto", "slot", "key"], "default": "core"},
                "dry": {"type": "boolean", "description": "干跑校验，不实际发送", "default": False},
            },
            "required": ["chat", "text"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_pat",
        "min_profile": "assistant",
        "description": "在私聊或群聊中拍一拍指定成员（免密钥）。",
        "annotations": {"readOnlyHint": False, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "chat": {"type": "string", "description": "所在会话（私聊填对方 wxid，群拍填 ...@chatroom）"},
                "patted": {"type": "string", "description": "被拍成员 wxid"},
            },
            "required": ["chat", "patted"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_revoke",
        "min_profile": "assistant",
        "description": "撤回已发送的消息（需提供发送返回或 newsync 事件中的 64 位 svr_msg_id / new_msg_id）。",
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
        "inputSchema": {
            "type": "object",
            "properties": {
                "chat": {"type": "string", "description": "所在私聊 wxid 或群 ...@chatroom"},
                "svr_msg_id": {"type": "integer", "description": "服务端 64 位消息 ID (new_msg_id)"},
                "create_time": {"type": "integer", "description": "原消息创建时间秒级时间戳", "default": 0},
            },
            "required": ["chat", "svr_msg_id"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_webhook",
        "min_profile": "assistant",
        "description": (
            "查看或测试微信实时推送 Webhook（action='get'/'test' 在 assistant 档可用；"
            "action='set'/'clear' 需要 full 档位）。"
        ),
        "annotations": {"readOnlyHint": False, "destructiveHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["get", "test", "set", "clear"], "default": "get"},
                "url": {"type": "string", "description": "接收 Webhook URL（set/test 可用）"},
                "secret": {"type": "string", "description": "HMAC-SHA256 签名密钥（可选）"},
                "self_echo": {"type": "boolean", "description": "是否也推送自己发出的消息", "default": False},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_chatroom_manage",
        "min_profile": "full",
        "description": "群聊管理（高危操作）：建群、拉人、邀请、踢人、审批入群、改群名、设群公告。",
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["create", "add", "invite", "delete", "approve", "topic", "announcement"],
                },
                "chatroom": {"type": "string", "description": "群 ID（除 create 外均必填）"},
                "members": {"type": "array", "items": {"type": "string"}, "description": "成员 wxid 列表"},
                "topic": {"type": "string", "description": "群名称（create/topic 用）"},
                "announcement": {"type": "string", "description": "群公告文本（announcement 用）"},
                "reason": {"type": "string", "description": "邀请附言（invite 用）"},
                "ticket": {"type": "string", "description": "入群审批票据（approve 用）"},
                "inviter": {"type": "string", "description": "邀请人 wxid（approve 用）"},
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_contact_manage",
        "min_profile": "full",
        "description": "联系人管理（高危操作）：批量查资料（get）、加好友/通过/拒绝（verify）、删除好友（delete）。",
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["get", "verify", "delete"]},
                "wxid": {"type": "string", "description": "目标 wxid 或陌生人票据"},
                "wxids": {"type": "array", "items": {"type": "string"}, "description": "get 模式批量 wxid 列表"},
                "verify_action": {"type": "string", "enum": ["request", "add", "accept", "reject"], "default": "request"},
                "ticket": {"type": "string"},
                "content": {"type": "string", "description": "打招呼附言"},
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_sns_publish",
        "min_profile": "full",
        "description": "朋友圈写入互动（高危操作）：发动态（默认 privacy=1 仅自己可见）、点赞、评论、删动态/改私密。",
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["post", "like", "comment", "op"]},
                "text": {"type": "string", "description": "post 文案"},
                "url": {"type": "string", "description": "post 链接卡片 URL"},
                "title": {"type": "string", "description": "post 链接卡片标题"},
                "privacy": {"type": "integer", "description": "0 公开，1 仅自己可见", "default": 1},
                "id": {"type": "integer", "description": "like/comment/op 目标朋友圈 64 位 id"},
                "to_user": {"type": "string", "description": "like/comment 目标用户 wxid"},
                "content": {"type": "string", "description": "comment 评论文本"},
                "op_type": {"type": "integer", "description": "op 操作码：1删动态 3取消赞 4删评 5设私密 6设公开"},
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "wx_raw_cgi",
        "min_profile": "full",
        "description": "底层 Raw Protobuf Wire 透传网关（调试/扩展专用）。",
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
        "inputSchema": {
            "type": "object",
            "properties": {
                "uri": {"type": "string"},
                "cmdid": {"type": "integer"},
                "req_b64": {"type": "string", "default": ""},
                "with_basereq": {"type": "integer", "default": 1},
                "scene": {"type": "integer", "default": 0},
            },
            "required": ["uri", "cmdid"],
            "additionalProperties": False,
        },
    },
]


def allowed_tools(cfg: McpConfig) -> list[dict[str, Any]]:
    rank = PROFILES[cfg.profile]
    return [t for t in TOOLS if PROFILES[t["min_profile"]] <= rank]


def execute_tool(cfg: McpConfig, name: str, args: dict[str, Any] | None) -> dict[str, Any]:
    a = dict(args or {})
    tool_def = next((t for t in TOOLS if t["name"] == name), None)
    if not tool_def:
        raise ValueError(f"未知工具: {name}")
    if PROFILES[tool_def["min_profile"]] > PROFILES[cfg.profile]:
        raise ValueError(
            f"当前 MCP profile='{cfg.profile}' 无权调用 '{name}'（需要 profile >= '{tool_def['min_profile']}'）"
        )

    if name == "wx_status":
        h = _http_call(cfg, "GET", "/health")
        try:
            r = _http_call(cfg, "GET", "/api/resolve")
        except HttpBridgeError as e:
            r = {"ok": False, "status": e.status, "error": e.detail}
        try:
            q = {"install": "1"} if a.get("install_sync", True) else None
            s = _http_call(cfg, "GET", "/api/sync/status", query=q)
        except HttpBridgeError as e:
            s = {"ok": False, "status": e.status, "error": e.detail}
        return {"health": h, "resolve": r, "sync": s}

    if name == "wx_find_contact":
        src = a.get("source") or "online"
        q = a.get("q") or ""
        kind = a.get("kind") or ("all" if src == "online" else "")
        limit = int(a.get("limit") or 50)
        if src == "stranger":
            if not q:
                raise ValueError("source='stranger' 时必须提供 q（微信号/手机号）")
            return _http_call(cfg, "GET", "/api/contacts/search", query={"query": q})
        if src == "db":
            return _http_call(cfg, "GET", "/api/contacts", query={"q": q, "kind": kind, "limit": limit})
        return _http_call(
            cfg,
            "GET",
            "/api/friends",
            query={
                "kind": kind or "all",
                "q": q,
                "detail": 1,
                "limit": limit,
                "refresh": 1 if a.get("refresh") else 0,
            },
        )

    if name == "wx_list_chats":
        return _http_call(cfg, "GET", "/api/chats", query={"limit": int(a.get("limit") or 50)})

    if name == "wx_read_messages":
        if a.get("q"):
            return _http_call(
                cfg,
                "GET",
                "/api/search",
                query={
                    "q": a["q"],
                    "chat": a.get("chat") or "",
                    "days": a.get("days", 30),
                    "limit": int(a.get("limit") or 20),
                },
            )
        if not a.get("chat"):
            raise ValueError("未传 q 时必须提供 chat")
        return _http_call(
            cfg,
            "GET",
            "/api/messages",
            query={
                "chat": a["chat"],
                "limit": int(a.get("limit") or 20),
                "before": a.get("before"),
            },
        )

    if name == "wx_recent_events":
        return _http_call(
            cfg,
            "GET",
            "/api/sync/recent",
            query={"since": int(a.get("since") or 0), "limit": int(a.get("limit") or 30)},
        )

    if name == "wx_chatroom_detail":
        return _http_call(cfg, "GET", "/api/chatrooms/detail", query={"chatroom": a["chatroom"]})

    if name == "wx_sns_read":
        mode = a.get("mode") or "timeline"
        if mode == "detail":
            return _http_call(cfg, "GET", "/api/sns/detail", query={"id": a.get("id")})
        if mode == "userpage":
            return _http_call(
                cfg,
                "GET",
                "/api/sns/userpage",
                query={"username": a.get("username"), "max_id": a.get("max_id", 0)},
            )
        return _http_call(cfg, "GET", "/api/sns/timeline", query={"max_id": a.get("max_id", 0)})

    if name == "wx_decode_media":
        act = a.get("action") or "decode"
        if act == "keys":
            return _http_call(cfg, "GET", "/api/media/keys", query={"refresh": 1 if a.get("refresh") else 0})
        if act == "lookup":
            q: dict[str, Any] = {"md5": a.get("md5") or ""}
            if a.get("kind"):
                q["kind"] = a["kind"]
            return _http_call(cfg, "GET", "/api/media/lookup", query=q)
        if act == "inspect":
            return _http_call(
                cfg,
                "POST",
                "/api/media/inspect",
                body={"path": a.get("path") or "", "data_b64": a.get("data_b64") or ""},
            )
        if act == "decode":
            body: dict[str, Any] = {
                "path": a.get("path") or "",
                "data_b64": a.get("data_b64") or "",
                "return_b64": bool(a.get("return_b64", False)),
            }
            if a.get("md5"):
                body["md5"] = a["md5"]
            if a.get("kind"):
                body["kind"] = a["kind"]
            if a.get("svr_id") is not None:
                body["svr_id"] = int(a["svr_id"])
            if a.get("xor_key"):
                body["xor_key"] = a["xor_key"]
            if a.get("aes_key"):
                body["aes_key"] = a["aes_key"]
            return _http_call(cfg, "POST", "/api/media/decode", body=body)
        raise ValueError(f"不支持的 media action: {act}")

    if name == "wx_send_text":
        chat = str(a.get("chat") or "").strip()
        text = str(a.get("text") or "")
        _check_allowlist(cfg, chat)
        dry = bool(a.get("dry")) or cfg.dry_send
        return _http_call(
            cfg,
            "POST",
            "/api/send",
            body={"chat": chat, "text": text, "via": a.get("via") or "core", "dry": dry},
        )

    if name == "wx_pat":
        chat = str(a.get("chat") or "").strip()
        _check_allowlist(cfg, chat)
        return _http_call(cfg, "POST", "/api/pat", body={"chat": chat, "patted": a["patted"]})

    if name == "wx_revoke":
        chat = str(a.get("chat") or "").strip()
        _check_allowlist(cfg, chat)
        return _http_call(
            cfg,
            "POST",
            "/api/revoke",
            body={
                "chat": chat,
                "svr_msg_id": int(a["svr_msg_id"]),
                "create_time": int(a.get("create_time") or 0),
            },
        )

    if name == "wx_webhook":
        act = a.get("action") or "get"
        if act == "get":
            return _http_call(cfg, "GET", "/api/webhook")
        if act == "test":
            body = {}
            if a.get("url"):
                body["url"] = a["url"]
            if "secret" in a:
                body["secret"] = a["secret"]
            return _http_call(cfg, "POST", "/api/webhook/test", body=body)
        if PROFILES[cfg.profile] < PROFILES["full"]:
            raise ValueError(f"wx_webhook action='{act}' 需要 profile='full'（当前为 '{cfg.profile}'）")
        if act == "clear":
            return _http_call(cfg, "DELETE", "/api/webhook")
        if act == "set":
            body = {"url": a.get("url") or "", "self_echo": bool(a.get("self_echo", False))}
            if "secret" in a:
                body["secret"] = a["secret"]
            return _http_call(cfg, "POST", "/api/webhook", body=body)
        raise ValueError(f"不支持的 webhook action: {act}")

    if name == "wx_chatroom_manage":
        act = a.get("action")
        room = str(a.get("chatroom") or "").strip()
        if act != "create":
            _check_allowlist(cfg, room)
        routes = {
            "create": ("/api/chatrooms/create", {"members": a.get("members") or [], "topic": a.get("topic") or ""}),
            "add": ("/api/chatrooms/members/add", {"chatroom": room, "members": a.get("members") or []}),
            "invite": (
                "/api/chatrooms/members/invite",
                {"chatroom": room, "members": a.get("members") or [], "reason": a.get("reason") or ""},
            ),
            "delete": ("/api/chatrooms/members/delete", {"chatroom": room, "members": a.get("members") or []}),
            "approve": (
                "/api/chatrooms/members/approve",
                {
                    "chatroom": room,
                    "ticket": a.get("ticket") or "",
                    "inviter": a.get("inviter") or "",
                    "members": a.get("members") or [],
                },
            ),
            "topic": ("/api/chatrooms/topic", {"chatroom": room, "topic": a.get("topic") or ""}),
            "announcement": (
                "/api/chatrooms/announcement",
                {"chatroom": room, "announcement": a.get("announcement") or ""},
            ),
        }
        if act not in routes:
            raise ValueError(f"不支持的 chatroom action: {act}")
        ep, body = routes[act]
        return _http_call(cfg, "POST", ep, body=body)

    if name == "wx_contact_manage":
        act = a.get("action")
        if act == "get":
            return _http_call(cfg, "POST", "/api/contacts/get", body={"wxids": a.get("wxids") or a.get("wxid") or []})
        if act == "verify":
            return _http_call(
                cfg,
                "POST",
                "/api/contacts/verify",
                body={
                    "wxid": a.get("wxid") or "",
                    "action": a.get("verify_action") or "request",
                    "ticket": a.get("ticket") or "",
                    "content": a.get("content") or "",
                },
            )
        if act == "delete":
            return _http_call(cfg, "POST", "/api/contacts/delete", body={"wxid": a.get("wxid") or ""})
        raise ValueError(f"不支持的 contact action: {act}")

    if name == "wx_sns_publish":
        act = a.get("action")
        if act == "post":
            return _http_call(
                cfg,
                "POST",
                "/api/sns/post",
                body={
                    "text": a.get("text") or "",
                    "url": a.get("url") or "",
                    "title": a.get("title") or "",
                    "privacy": int(a.get("privacy", 1)),
                },
            )
        if act == "like":
            return _http_call(cfg, "POST", "/api/sns/like", body={"id": int(a["id"]), "to_user": a.get("to_user") or ""})
        if act == "comment":
            return _http_call(
                cfg,
                "POST",
                "/api/sns/comment",
                body={"id": int(a["id"]), "to_user": a.get("to_user") or "", "content": a.get("content") or ""},
            )
        if act == "op":
            return _http_call(
                cfg,
                "POST",
                "/api/sns/op",
                body={"id": int(a["id"]), "op_type": int(a["op_type"])},
            )
        raise ValueError(f"不支持的 sns action: {act}")

    if name == "wx_raw_cgi":
        return _http_call(
            cfg,
            "POST",
            "/api/rawcgi",
            body={
                "uri": a["uri"],
                "cmdid": int(a["cmdid"]),
                "req_b64": a.get("req_b64") or "",
                "with_basereq": int(a.get("with_basereq", 1)),
                "scene": int(a.get("scene") or 0),
            },
        )

    raise ValueError(f"未实现的工具: {name}")


# ── MCP JSON-RPC 2.0 Dispatcher ──────────────────────────────────────────

def handle_jsonrpc(cfg: McpConfig, msg: dict[str, Any]) -> dict[str, Any] | None:
    req_id = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}

    # Notifications have no id and expect no response
    if req_id is None:
        return None

    def ok(result: Any) -> dict[str, Any]:
        return {"jsonrpc": "2.0", "id": req_id, "result": result}

    def err(code: int, message: str, data: Any = None) -> dict[str, Any]:
        e: dict[str, Any] = {"code": code, "message": message}
        if data is not None:
            e["data"] = data
        return {"jsonrpc": "2.0", "id": req_id, "error": e}

    if method == "initialize":
        proto = params.get("protocolVersion") or "2024-11-05"
        return ok({
            "protocolVersion": proto,
            "capabilities": {
                "tools": {"listChanged": False},
                "resources": {"listChanged": False},
            },
            "serverInfo": {"name": "wxr-wechat-mcp", "version": "1.0.0"},
            "instructions": (
                f"WeChat macOS 4.2 MCP Bridge (upstream={cfg.base_url}, profile={cfg.profile}). "
                "读消息前先用 wx_find_contact 确认目标 wxid，发消息可先传 dry=true 校验。"
            ),
        })

    if method == "ping":
        return ok({})

    if method == "tools/list":
        tools_out = [
            {
                "name": t["name"],
                "description": t["description"],
                "inputSchema": t["inputSchema"],
                "annotations": t.get("annotations", {}),
            }
            for t in allowed_tools(cfg)
        ]
        return ok({"tools": tools_out})

    if method == "tools/call":
        name = params.get("name") or ""
        arguments = params.get("arguments") or {}
        try:
            res = execute_tool(cfg, name, arguments)
            return ok({
                "content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}],
                "isError": False,
            })
        except HttpBridgeError as e:
            return ok({
                "content": [{"type": "text", "text": json.dumps({"ok": False, "status": e.status, "error": e.detail}, ensure_ascii=False, indent=2)}],
                "isError": True,
            })
        except Exception as e:
            return ok({
                "content": [{"type": "text", "text": f"Error: {e}"}],
                "isError": True,
            })

    if method == "resources/list":
        return ok({
            "resources": [
                {
                    "uri": "wxr://status",
                    "name": "WeChat & Agent Live Status",
                    "description": "当前 wxr sendapi、wxagent 注入态、self_wxid 与 newsync 状态",
                    "mimeType": "application/json",
                },
                {
                    "uri": "wxr://capabilities",
                    "name": "MCP Profile & Guardrails",
                    "description": "当前 MCP 权限档位、白名单配置与已启用工具列表",
                    "mimeType": "application/json",
                },
            ]
        })

    if method == "resources/read":
        uri = params.get("uri") or ""
        if uri == "wxr://status":
            try:
                data = execute_tool(cfg, "wx_status", {"install_sync": False})
            except Exception as e:
                data = {"ok": False, "error": str(e)}
            return ok({
                "contents": [{"uri": uri, "mimeType": "application/json", "text": json.dumps(data, ensure_ascii=False, indent=2)}]
            })
        if uri == "wxr://capabilities":
            data = {
                "upstream": cfg.base_url,
                "profile": cfg.profile,
                "allow_chats": cfg.allow_chats,
                "dry_send": cfg.dry_send,
                "tools": [t["name"] for t in allowed_tools(cfg)],
            }
            return ok({
                "contents": [{"uri": uri, "mimeType": "application/json", "text": json.dumps(data, ensure_ascii=False, indent=2)}]
            })
        return err(-32602, f"未知 resource uri: {uri}")

    return err(-32601, f"未知方法: {method}")


def serve_stdio(cfg: McpConfig):
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception as e:
            out = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {e}"}}
            sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
            sys.stdout.flush()
            continue
        resp = handle_jsonrpc(cfg, msg)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


def serve_http(cfg: McpConfig, host: str = "127.0.0.1", port: int = 8780, cors: str = ""):
    class McpHttpHandler(BaseHTTPRequestHandler):
        server_version = "wxr-mcp/1"

        def log_message(self, fmt, *a):
            if a and str(a[1]).startswith(("4", "5")):
                print(f"[wxr-mcp] {self.address_string()} {fmt % a}", file=sys.stderr, flush=True)

        def end_headers(self):
            if cors:
                self.send_header("Access-Control-Allow-Origin", cors)
                self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization")
                self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            super().end_headers()

        def do_OPTIONS(self):
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def _send_json(self, obj: Any, code: int = 200):
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            if self.path == "/health":
                return self._send_json({
                    "ok": True,
                    "upstream": cfg.base_url,
                    "profile": cfg.profile,
                    "tools": len(allowed_tools(cfg)),
                })
            return self._send_json({"ok": False, "error": "POST /mcp for JSON-RPC 2.0"}, 404)

        def do_POST(self):
            if self.path not in ("/mcp", "/"):
                return self._send_json({"ok": False, "error": "Not found"}, 404)
            n = int(self.headers.get("Content-Length") or 0)
            try:
                msg = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
            except Exception as e:
                return self._send_json({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(e)}}, 400)
            resp = handle_jsonrpc(cfg, msg)
            if resp is None:
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            return self._send_json(resp)

    srv = ThreadingHTTPServer((host, port), McpHttpHandler)
    srv.daemon_threads = True
    print(f"wxr mcp (HTTP) → http://{host}:{port}/mcp  (upstream={cfg.base_url}, profile={cfg.profile})",
          file=sys.stderr, flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


def print_client_config(cfg: McpConfig):
    import pathlib
    root = str(pathlib.Path(__file__).resolve().parents[2])
    snippet = {
        "mcpServers": {
            "wechat": {
                "command": f"{root}/wxr",
                "args": ["mcp", "--url", cfg.base_url, "--profile", cfg.profile],
                "env": {"WXR_TOKEN": cfg.token} if cfg.token else {},
            }
        }
    }
    print(json.dumps(snippet, ensure_ascii=False, indent=2))


def main(argv: list[str] | None = None):
    p = argparse.ArgumentParser(description="微信 MCP Server（解耦桥接 wxr sendapi :8779）")
    p.add_argument("--url", default=os.environ.get("WXR_SENDAPI_URL") or "http://127.0.0.1:8779",
                   help="上游 sendapi 地址（默认 http://127.0.0.1:8779）")
    p.add_argument("--token", default=os.environ.get("WXR_TOKEN") or "", help="上游 sendapi 访问令牌")
    p.add_argument("--profile", default=os.environ.get("WXR_MCP_PROFILE") or "assistant",
                   choices=["readonly", "assistant", "full"],
                   help="工具权限档位：readonly / assistant（默认）/ full")
    p.add_argument("--allow-chats", default=os.environ.get("WXR_MCP_ALLOW_CHATS") or "",
                   help="可选：允许写操作的目标会话白名单（逗号分隔）")
    p.add_argument("--dry-send", action="store_true",
                   default=os.environ.get("WXR_MCP_DRY_SEND", "") in ("1", "true", "yes"),
                   help="强制 wx_send_text 走 dry=true 干跑模式")
    p.add_argument("--http", action="store_true", help="使用 HTTP 模式而非 stdio（默认监听 127.0.0.1:8780/mcp）")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=int(os.environ.get("WXR_MCP_PORT") or 8780))
    p.add_argument("--cors", nargs="?", const="*", default=os.environ.get("WXR_CORS_ORIGIN") or "",
                   help="HTTP 模式下启用 CORS（默认 *）")
    p.add_argument("--print-config", action="store_true", help="打印通用 mcpServers 配置 JSON 后退出")
    a = p.parse_args(argv)

    allow = [x.strip() for x in a.allow_chats.split(",") if x.strip()]
    cfg = McpConfig(
        base_url=a.url,
        token=a.token,
        profile=a.profile,
        allow_chats=allow,
        dry_send=a.dry_send,
    )
    if a.print_config:
        print_client_config(cfg)
        return
    if a.http:
        serve_http(cfg, host=a.host, port=a.port, cors=a.cors)
    else:
        serve_stdio(cfg)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        traceback.print_exc(file=sys.stderr)
        raise SystemExit(1)
