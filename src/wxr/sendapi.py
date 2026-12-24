#!/usr/bin/env python3
"""微信收发服务 · 独立本地 HTTP 服务（stdlib，零第三方依赖）。

跟 `wxr web`（8777，浏览/总结/草稿）分开：这个是**通道**，只做收发，
不需要账号密钥也能发消息（发送走进程内 agent，读消息才需要密钥）。

  python3 -m wxr.sendapi                 # http://127.0.0.1:8779
  python3 -m wxr.sendapi --port 9000 --token s3cret

接口（都只绑 127.0.0.1）：
  GET  /                     控制台页面
  GET  /health               agent 在不在、微信版本、是否已定位到输入框
  GET  /api/status           agent 详情（含定位/控件树）
  GET  /api/tree             控件树（诊断用）
  GET  /api/log              agent 日志环
  POST /api/send             {chat, text, dry?, action?} → 真发
  GET  /api/messages         ?chat=&limit=&before=&after=  读消息/翻历史（要密钥）
  GET  /api/search           ?q=&chat=&days=&limit=        消息全文搜索（要密钥）
  GET  /api/chats            ?limit=        会话列表（要密钥）
  GET  /api/contacts         ?q=&kind=&limit=  联系人/群/公众号（要密钥）
  GET  /api/events           SSE；不带 chat 推全部会话（要密钥）
  POST /api/ping             保活

约定：
  · 发送成功只代表「Qt 槽被调用」；`receipt` 是回查 DB 的结果（true/false/null=查不了），
    失败不自动重试，避免重复发。
  · 设了 token 时，请求带 `X-WXR-Token: <token>` 或 `?token=<token>`。
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import threading
import time
import traceback
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import agent as A

# wxr.config.ConfigError 继承自 SystemExit（CLI 语义：打印提示后退出），
# 在 HTTP 层必须一起接住，否则会穿透到 socketserver 把连接掐断。
_CATCH = (Exception, SystemExit)

HERE = pathlib.Path(__file__).resolve().parent
UI = HERE / "sendapi_ui.html"

# agent 是单连接的，串行化所有调用
_LOCK = threading.Lock()
TOKEN = ""


def _agent(op: str, timeout: float = 20.0, **params):
    """调 agent，失败返回 (None, err)；不抛。"""
    with _LOCK:
        try:
            return A.call(op, timeout=timeout, **params), None
        except A.AgentError as e:
            return None, {"code": e.code, "error": str(e)}
        except Exception as e:                      # noqa: BLE001
            return None, {"code": 9, "error": f"{type(e).__name__}: {e}"}


def _http_code(code: int) -> int:
    return {7: 503, 1: 400, 2: 404, 3: 409, 4: 500, 6: 409}.get(code, 502)


def _receipt(chat: str, text: str):
    """回查 DB 确认落库；没配置密钥/读不了就返回 None。"""
    try:
        from . import core
        return core._verify_receipt(chat, text, timeout=2.5)
    except _CATCH:                                   # noqa: BLE001
        return None


def _messages(chat: str, limit: int = 20, before=None, after=None, before_ts=None):
    from . import core
    return core.messages(chat, limit=int(limit), before_id=before,
                         before_ts=before_ts, after_ts=after)


def _resolve(chat: str) -> str:
    from . import core
    return core.resolve(chat)


def _resolve_wxid_safe(chat: str) -> str:
    """尽量把备注/群名转成 wxid；没配 DB 密钥时不抛异常，原样返回。"""
    s = (chat or "").strip()
    if not s:
        return ""
    if s == "filehelper" or s.endswith("@chatroom") or s.startswith(("wxid_", "gh_")):
        return s
    try:
        from . import core
        r = core.resolve(s)
        if r and r != s:
            return r
    except (Exception, SystemExit):
        pass
    return ""


def _search(q: str, chat: str = "", days: float = 30, limit: int = 50):
    """复用 wxr web 的搜索（按会话分表 LIKE，带时间窗避免全库扫）。"""
    from .web.server import _search as impl
    return impl(q, _resolve(chat) if chat else None, float(days), int(limit))


_chats_cache = {"ts": 0.0, "v": []}


def _chats(limit: int = 200):
    """会话列表：core.chat_list 要解析每张消息表，缓存 20s。"""
    if time.time() - _chats_cache["ts"] < 20 and _chats_cache["v"]:
        return _chats_cache["v"][:int(limit)]
    from . import core
    rows = core.chat_list()
    _chats_cache.update(ts=time.time(), v=rows)
    return rows[:int(limit)]


def _contacts(q: str = "", kind: str = "", limit: int = 8000):
    from . import core
    rows = core.contacts(limit=max(int(limit), 20000))
    if kind:
        rows = [c for c in rows if c["kind"] == kind]
    if q:
        ql = q.lower()
        rows = [c for c in rows
                if ql in c["name"].lower() or ql in c["username"].lower()
                or ql in (c["alias"] or "").lower()]
    return rows[:int(limit)]


def _msg_ev(m: dict, chat: str, name: str) -> dict:
    """包一层事件外壳。

    注意：消息字典本身带 `type`（文本/图片/卡片…），直接 `{"type":"message", **m}`
    会被它覆盖掉，客户端就再也认不出这是消息事件——这里把消息类型挪到 `kind`。
    """
    d = dict(m)
    d.update({"type": "message", "chat": chat, "name": name or chat,
              "kind": m.get("type") or ""})
    return d


class H(BaseHTTPRequestHandler):
    server_version = "wxr-sendapi/1"
    protocol_version = "HTTP/1.1"

    # ── 基础设施 ──────────────────────────────────────────────
    def log_message(self, fmt, *a):                  # 安静点，只留错误
        if a and str(a[1]).startswith(("4", "5")):
            print(f"[sendapi] {self.address_string()} {fmt % a}", flush=True)

    def _json(self, obj, code: int = 200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _html(self, text: str):
        body = text.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _qs(self):
        u = urllib.parse.urlparse(self.path)
        return u.path, {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}

    def _authed(self, qs) -> bool:
        if not TOKEN:
            return True
        if qs.get("token") == TOKEN:
            return True
        return self.headers.get("X-WXR-Token") == TOKEN

    def _body(self) -> dict:
        n = int(self.headers.get("Content-Length") or 0)
        if not n:
            return {}
        raw = self.rfile.read(n)
        try:
            return json.loads(raw.decode() or "{}")
        except Exception:                            # noqa: BLE001
            return {"_bad": raw[:200].decode("utf-8", "replace")}

    def _fail(self, e):
        try:
            self._json({"ok": False, "error": f"{type(e).__name__}: {e}"}, 500)
        except Exception:                            # noqa: BLE001  头已发出去就没办法了
            pass

    # ── GET ──────────────────────────────────────────────────
    def do_GET(self):
        try:
            self._get()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except _CATCH as e:                          # noqa: BLE001
            self._fail(e)

    def _get(self):
        path, qs = self._qs()
        if path == "/" and self._authed(qs):
            return self._html(UI.read_text() if UI.exists() else "<h1>wxr sendapi</h1>")
        if not self._authed(qs):
            return self._json({"ok": False, "error": "token 不对"}, 401)

        if path == "/health":
            d, err = _agent("ping", 3.0)
            return self._json({"ok": d is not None, "agent": d or err,
                               "sock": str(A.sock_path()), "ts": int(time.time())})
        if path == "/api/status":
            d, err = _agent("status", 25.0)
            return self._json({"ok": True, **d} if d else {"ok": False, **err},
                              200 if d else _http_code(err["code"]))
        if path == "/api/resolve":
            d, err = _agent("resolve", 20.0)
            return self._json({"ok": True, **d} if d else {"ok": False, **err},
                              200 if d else _http_code(err["code"]))
        if path == "/api/tree":
            d, err = _agent("tree", 25.0)
            return self._json({"ok": True, **d} if d else {"ok": False, **err},
                              200 if d else _http_code(err["code"]))
        if path == "/api/log":
            d, err = _agent("log", 5.0)
            return self._json({"ok": True, **d} if d else {"ok": False, **err},
                              200 if d else _http_code(err["code"]))
        if path == "/api/chats":
            try:
                return self._json({"ok": True, "chats": _chats(qs.get("limit", 200))})
            except _CATCH as e:                      # noqa: BLE001
                return self._json({"ok": False, "error": f"{type(e).__name__}: {e}",
                                   "hint": "读会话需要 wxr init 配好账号密钥"}, 409)
        if path == "/api/contacts":
            try:
                rows = _contacts(qs.get("q", ""), qs.get("kind", ""), qs.get("limit", 8000))
                return self._json({"ok": True, "count": len(rows), "contacts": rows})
            except _CATCH as e:                      # noqa: BLE001
                return self._json({"ok": False, "error": f"{type(e).__name__}: {e}",
                                   "hint": "读联系人需要 wxr init 配好账号密钥"}, 409)
        if path == "/api/search":
            q = qs.get("q", "").strip()
            if not q:
                return self._json({"ok": False, "error": "缺 q"}, 400)
            try:
                rows = _search(q, qs.get("chat", ""), qs.get("days", 30), qs.get("limit", 50))
                return self._json({"ok": True, "q": q, "count": len(rows), "hits": rows})
            except _CATCH as e:                      # noqa: BLE001
                return self._json({"ok": False, "error": f"{type(e).__name__}: {e}",
                                   "hint": "搜索需要 wxr init 配好账号密钥"}, 409)
        if path == "/api/messages":
            chat = qs.get("chat", "")
            if not chat:
                return self._json({"ok": False, "error": "缺 chat"}, 400)
            try:
                ms = _messages(chat, qs.get("limit", 20),
                               before=int(qs["before"]) if qs.get("before") else None,
                               after=int(qs["after"]) if qs.get("after") else None,
                               before_ts=int(qs["before_ts"]) if qs.get("before_ts") else None)
                return self._json({"ok": True, "chat": chat,
                                   "resolved": _resolve(chat), "count": len(ms),
                                   "next_before": ms[0]["id"] if ms else None,
                                   "messages": ms})
            except _CATCH as e:                      # noqa: BLE001
                return self._json({"ok": False, "error": f"{type(e).__name__}: {e}",
                                   "hint": "读消息需要 wxr init 配好账号密钥"}, 409)
        if path == "/api/events":
            return self._sse(qs)
        return self._json({"ok": False, "error": "无此接口"}, 404)

    def _sse(self, qs):
        chat = qs.get("chat", "")
        if not chat:
            return self._sse_all(qs)
        limit_s = float(qs.get("seconds", 300))
        try:
            first = _messages(chat, 1)
        except _CATCH as e:                          # noqa: BLE001
            return self._json({"ok": False, "chat": chat,
                               "error": f"{type(e).__name__}: {e}",
                               "hint": "订阅新消息需要 wxr init 配好账号密钥"}, 409)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        last, t0 = 0, time.time()
        try:
            if first:
                last = first[-1]["id"]
                self._ev({"type": "hello", "chat": chat, "last_id": last})
            while time.time() - t0 < limit_s:
                try:
                    for m in _messages(chat, 30):
                        if m["id"] > last:
                            last = m["id"]
                            self._ev(_msg_ev(m, chat, ""))
                except _CATCH as e:                  # noqa: BLE001
                    self._ev({"type": "error", "error": f"{type(e).__name__}: {e}"})
                    break
                time.sleep(1.5)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            try:
                self.wfile.write(b": bye\n\n")
            except Exception:                        # noqa: BLE001
                pass

    def _sse_all(self, qs):
        """不带 chat：订阅所有会话。先回放最近三个会话的末几条，再推增量。"""
        from . import core
        try:
            base = core.session_rows()
        except _CATCH as e:                          # noqa: BLE001
            return self._json({"ok": False, "error": f"{type(e).__name__}: {e}",
                               "hint": "订阅新消息需要 wxr init 配好账号密钥"}, 409)
        limit_s = float(qs.get("seconds", 600))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        seen: dict = {}
        pending: dict = {}
        try:
            try:
                nm = core.names()
            except _CATCH:                           # noqa: BLE001
                nm = {}
            base.sort(key=lambda r: -r["last_ts"])
            self._ev({"type": "hello", "chats": len(base), "ts": int(time.time())})
            for r in base[:3]:
                u = r["username"]
                try:
                    ms = core.messages(u, 5)
                except _CATCH:                       # noqa: BLE001
                    continue
                if ms:
                    seen[u] = ms[-1]["id"]
                self._ev({"type": "backfill", "chat": u, "name": nm.get(u, u), "messages": ms})
            last = {r["username"]: r["last_ts"] for r in base}
            t0 = time.time()
            while time.time() - t0 < limit_s:
                try:
                    rows = core.session_rows()
                except _CATCH as e:                  # noqa: BLE001
                    self._ev({"type": "error", "error": f"{type(e).__name__}: {e}"})
                    break
                changed = [r for r in rows if last.get(r["username"], -1) != r["last_ts"]]
                if changed:
                    try:
                        nm = core.names()
                    except _CATCH:                   # noqa: BLE001
                        pass
                for r in changed[:8]:
                    u = r["username"]
                    last[u] = r["last_ts"]
                    # SessionTable 的 last_timestamp 往往比 Msg_* 的插入早一步提交，
                    # 所以这里挂一个 10s 的待查窗口，下几轮接着把正文取回来。
                    pending[u] = time.time() + 10
                    self._ev({"type": "activity", "chat": u, "name": nm.get(u, u),
                              "last_ts": r["last_ts"], "unread": r["unread"],
                              "summary": (r["summary"] or "")[:120]})
                for u in list(pending):
                    try:
                        ms = core.messages(u, 20)
                    except _CATCH as e:              # noqa: BLE001
                        self._ev({"type": "error", "stage": "messages", "chat": u,
                                  "error": f"{type(e).__name__}: {e}"})
                        pending.pop(u, None)
                        continue
                    hi = seen.get(u, 0)
                    fresh = [m for m in ms if m["id"] > hi]
                    if fresh:
                        seen[u] = fresh[-1]["id"]
                        for m in fresh:
                            self._ev(_msg_ev(m, u, nm.get(u, u)))
                        pending.pop(u, None)
                    elif time.time() > pending[u]:
                        pending.pop(u, None)
                time.sleep(1.2)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            try:
                self.wfile.write(b": bye\n\n")
            except Exception:                        # noqa: BLE001
                pass

    def _ev(self, obj):
        self.wfile.write(b"data: " + json.dumps(obj, ensure_ascii=False).encode() + b"\n\n")
        self.wfile.flush()

    # ── POST ─────────────────────────────────────────────────
    def do_POST(self):
        try:
            self._post()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except _CATCH as e:                          # noqa: BLE001
            self._fail(e)

    def _post(self):
        path, qs = self._qs()
        if not self._authed(qs):
            return self._json({"ok": False, "error": "token 不对"}, 401)
        b = self._body()
        if "_bad" in b:
            return self._json({"ok": False, "error": "body 不是 JSON", "raw": b["_bad"]}, 400)

        if path in ("/api/send", "/api/ping"):
            op = "ping" if path == "/api/ping" else "send"
            params = {}
            if op == "send":
                chat, text = (b.get("chat") or "").strip(), b.get("text") or ""
                wxid = (b.get("wxid") or "").strip()
                via = (b.get("via") or "core").strip()
                if via not in ("core", "auto", "slot", "key"):
                    return self._json({"ok": False, "error": f"不支持的 via: {via}"}, 400)
                if not (chat or wxid) or not text:
                    return self._json({"ok": False, "error": "缺 chat/wxid 或 text"}, 400)
                if not wxid and chat:
                    wxid = _resolve_wxid_safe(chat)
                params = {"chat": chat or wxid, "text": text,
                          "dry": bool(b.get("dry")), "action": int(b.get("action", 0)),
                          "switch_chat": bool(b.get("switch_chat", via != "core")),
                          "via": via, "wxid": wxid or None}
            d, err = _agent(op, 40.0 if op == "send" else 5.0, **params)
            if d is None:
                return self._json({"ok": False, **err, "sock": str(A.sock_path())},
                                  _http_code(err["code"]))
            out = {"ok": True, **(d or {})}
            if op == "send" and not params["dry"]:
                out["receipt"] = _receipt(params["chat"], params["text"])
            return self._json(out)
        return self._json({"ok": False, "error": "无此接口"}, 404)


def serve(host="127.0.0.1", port=8779, token=""):
    global TOKEN
    TOKEN = token or os.environ.get("WXR_TOKEN", "")
    srv = ThreadingHTTPServer((host, port), H)
    srv.daemon_threads = True
    print(f"wxr sendapi → http://{host}:{port}  (agent socket: {A.sock_path()})", flush=True)
    if TOKEN:
        print("已启用 token（X-WXR-Token / ?token=）", flush=True)
    d, err = _agent("ping", 3.0)
    print("agent: " + ("在跑 pid=%s 微信 %s" % (d.get("pid"), d.get("version")) if d
                       else f"未就绪 → {err['error']}"), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


def main(argv=None):
    p = argparse.ArgumentParser(description="微信收发服务（本地 HTTP）")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8779)
    p.add_argument("--token", default="", help="留空=不校验（只绑本机时通常不需要）")
    a = p.parse_args(argv)
    serve(a.host, a.port, a.token)


if __name__ == "__main__":
    try:
        main()
    except Exception:                                # noqa: BLE001
        traceback.print_exc()
        raise SystemExit(1)
