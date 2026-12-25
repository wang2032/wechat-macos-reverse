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
import base64
import hashlib
import hmac
import json
import os
import pathlib
import queue
import threading
import time
import traceback
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import agent as A

# wxr.config.ConfigError 继承自 SystemExit（CLI 语义：打印提示后退出），
# 在 HTTP 层必须一起接住，否则会穿透到 socketserver 把连接掐断。
_CATCH = (Exception, SystemExit)

HERE = pathlib.Path(__file__).resolve().parent
UI = pathlib.Path(os.environ.get("WXR_SENDAPI_UI") or (HERE / "sendapi_ui"))
_UI_FALLBACK = HERE / "sendapi_ui.html"

_STATIC_MIME = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".svg": "image/svg+xml",
    ".png": "image/png",
}

_MEDIA_MIME = {
    "jpeg": "image/jpeg",
    "jpg": "image/jpeg",
    "png": "image/png",
    "gif": "image/gif",
    "webp": "image/webp",
    "bmp": "image/bmp",
    "tiff": "image/tiff",
    "wxgf": "application/octet-stream",
    "wav": "audio/wav",
    "mp4": "video/mp4",
    "heic": "image/heic",
    "opus": "audio/ogg",
    "silk": "application/octet-stream",
    "amr": "audio/amr",
}

# agent 是单连接的，串行化所有调用
_LOCK = threading.Lock()
TOKEN = ""
CORS_ORIGIN = ""

_MSG_KIND = {
    1: "文本", 3: "图片", 34: "语音", 43: "视频", 47: "表情",
    48: "位置", 49: "卡片", 50: "通话", 10000: "系统", 10002: "撤回",
}


class _WebhookHub:
    """Webhook 配置与异步投递（不依赖本地 SQLite 密钥）。"""

    def __init__(self):
        self._lock = threading.Lock()
        self._urls: list[str] = []
        self._secret: str = ""
        self._self_echo: bool = False
        self._pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix="wxr-wh")
        self._sent = 0
        self._failed = 0
        self._last_ts = 0
        self._last_status: int | None = None
        self._last_error = ""

    def configure(self, urls: list[str] | None = None, secret: str | None = None,
                  self_echo: bool | None = None):
        with self._lock:
            if urls is not None:
                clean = []
                for u in urls:
                    s = (u or "").strip()
                    if s and s not in clean:
                        clean.append(s)
                self._urls = clean
            if secret is not None:
                self._secret = secret
            if self_echo is not None:
                self._self_echo = bool(self_echo)

    def clear(self):
        with self._lock:
            self._urls = []
            self._secret = ""

    def enabled(self) -> bool:
        with self._lock:
            return bool(self._urls)

    def snapshot(self) -> dict:
        with self._lock:
            return {
                "enabled": bool(self._urls),
                "urls": list(self._urls),
                "has_secret": bool(self._secret),
                "self_echo": self._self_echo,
                "stats": {
                    "sent": self._sent,
                    "failed": self._failed,
                    "last_ts": self._last_ts,
                    "last_status": self._last_status,
                    "last_error": self._last_error,
                },
            }

    def dispatch(self, event: dict):
        with self._lock:
            if not self._urls:
                return
            if event.get("mine") and not self._self_echo:
                return
            urls = list(self._urls)
            secret = self._secret
        payload = json.dumps(event, ensure_ascii=False).encode("utf-8")
        for u in urls:
            self._pool.submit(self._post_one, u, payload, secret)

    def _post_one(self, url: str, payload: bytes, secret: str, event_name: str = "message"):
        headers = {
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "wxr-sendapi/1",
            "X-WXR-Event": event_name,
        }
        if secret:
            sig = hmac.new(secret.encode("utf-8"), payload, hashlib.sha256).hexdigest()
            headers["X-WXR-Signature"] = f"sha256={sig}"
        last_status: int | None = None
        last_err = ""
        ok = False
        for attempt in range(2):
            req = urllib.request.Request(url, data=payload, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=8.0) as resp:
                    last_status = int(resp.status)
                    resp.read()
                if 200 <= last_status < 300:
                    ok = True
                    last_err = ""
                    break
                last_err = f"HTTP {last_status}"
            except urllib.error.HTTPError as e:
                last_status = int(e.code)
                last_err = f"HTTP {e.code}"
                if 400 <= e.code < 500:
                    break
            except Exception as e:                      # noqa: BLE001
                last_err = f"{type(e).__name__}: {e}"
            if attempt == 0:
                time.sleep(0.3)
        with self._lock:
            self._last_ts = int(time.time())
            self._last_status = last_status
            self._last_error = last_err
            if ok:
                self._sent += 1
            else:
                self._failed += 1
        return {"url": url, "ok": ok, "status": last_status, "error": last_err}

    def send_test(self, urls_override: list[str] | None = None,
                  secret_override: str | None = None) -> list[dict]:
        with self._lock:
            urls = list(urls_override) if urls_override is not None else list(self._urls)
            secret = secret_override if secret_override is not None else self._secret
        ev = {
            "type": "test",
            "source": "wxr-sendapi",
            "ts": int(time.time()),
            "text": "wxr webhook test ping",
        }
        payload = json.dumps(ev, ensure_ascii=False).encode("utf-8")
        results = []
        for u in urls:
            t0 = time.monotonic()
            r = self._post_one(u, payload, secret, event_name="test")
            r["elapsed_ms"] = int((time.monotonic() - t0) * 1000)
            results.append(r)
        return results


_WEBHOOK = _WebhookHub()


class _RealtimeSyncHub:
    """免 SQLite 实时消息总线：通过 agent sync_poll 唤醒，广播给 SSE 与 Webhook。"""

    def __init__(self):
        self._lock = threading.Lock()
        self._subs: set[queue.Queue] = set()
        self._thread: threading.Thread | None = None
        self._running = False
        self._seq = 0
        self._hooked = False
        self._self_wxid = ""
        self._last_error = ""

    def ensure_started(self):
        with self._lock:
            if self._running and self._thread and self._thread.is_alive():
                return
            self._running = True
            self._thread = threading.Thread(target=self._loop, name="wxr-sync-hub", daemon=True)
            self._thread.start()

    def stop(self):
        with self._lock:
            self._running = False

    def subscribe(self) -> queue.Queue:
        q: queue.Queue = queue.Queue(maxsize=256)
        with self._lock:
            self._subs.add(q)
        self.ensure_started()
        return q

    def unsubscribe(self, q: queue.Queue):
        with self._lock:
            self._subs.discard(q)

    def status(self) -> dict:
        with self._lock:
            return {
                "running": bool(self._running and self._thread and self._thread.is_alive()),
                "hooked": self._hooked,
                "seq": self._seq,
                "subscribers": len(self._subs),
                "self_wxid": self._self_wxid,
                "last_error": self._last_error,
            }

    def _need_poll(self) -> bool:
        with self._lock:
            has_subs = bool(self._subs)
        return has_subs or _WEBHOOK.enabled()

    def _resolve_self_wxid(self):
        if self._self_wxid:
            return
        try:
            r = A.resolve(timeout=5.0)
            w = (r.get("self_wxid") or "").strip()
            if w:
                with self._lock:
                    self._self_wxid = w
        except Exception:                                  # noqa: BLE001
            pass

    def _normalize_event(self, raw: dict) -> dict:
        from_u = raw.get("from_user") or ""
        to_u = raw.get("to_user") or ""
        sender = raw.get("sender") or from_u
        self_w = self._self_wxid
        mine = bool(self_w and (sender == self_w or from_u == self_w))
        if from_u.endswith("@chatroom"):
            chat = from_u
        elif mine and to_u:
            chat = to_u
        else:
            chat = from_u or to_u
        mt = int(raw.get("msg_type") or 0)
        push = raw.get("push_content") or ""
        chat_name = _lookup_display_name(chat)
        sender_name = _lookup_display_name(sender)
        if not sender_name and ": " in push and not mine:
            sender_name = push.split(": ", 1)[0].strip()
        return {
            "type": "message",
            "source": "newsync",
            "seq": int(raw.get("seq") or 0),
            "msg_id": int(raw.get("msg_id") or 0),
            "new_msg_id": int(raw.get("new_msg_id") or 0),
            "msg_seq": int(raw.get("msg_seq") or 0),
            "ts": int(raw.get("create_time") or 0),
            "msg_type": mt,
            "kind": _MSG_KIND.get(mt, f"type{mt}"),
            "chat": chat,
            "chat_name": chat_name,
            "from_user": from_u,
            "to_user": to_u,
            "sender": sender,
            "sender_name": sender_name,
            "mine": mine,
            "text": raw.get("text") or "",
            "raw_content": raw.get("raw_content") or "",
            "push_content": push,
        }

    def _loop(self):
        while True:
            with self._lock:
                if not self._running:
                    return
                since = self._seq
            if not self._need_poll():
                time.sleep(0.4)
                continue
            if not A.available():
                with self._lock:
                    self._hooked = False
                    self._last_error = "agent socket unavailable"
                time.sleep(1.0)
                continue
            try:
                if not self._hooked:
                    hk = A.sync_hook(True, timeout=10.0)
                    with self._lock:
                        self._hooked = bool(hk.get("hooked"))
                        self._seq = max(self._seq, int(hk.get("seq") or 0))
                        since = self._seq
                        self._last_error = ""
                    self._resolve_self_wxid()
                d = A.sync_poll(since=since, timeout_ms=15000, limit=50)
                with self._lock:
                    self._hooked = bool(d.get("hooked", self._hooked))
                    new_seq = int(d.get("seq") or since)
                    if new_seq > self._seq:
                        self._seq = new_seq
                    self._last_error = ""
                events = d.get("events") or []
                if events and not self._self_wxid:
                    self._resolve_self_wxid()
                for raw in events:
                    ev = self._normalize_event(raw)
                    with self._lock:
                        subs = list(self._subs)
                    for q in subs:
                        try:
                            q.put_nowait(ev)
                        except queue.Full:
                            pass
                    _WEBHOOK.dispatch(ev)
            except A.AgentError as e:
                with self._lock:
                    self._hooked = False
                    self._last_error = str(e)
                time.sleep(1.5 if e.code == 7 else 0.8)
            except Exception as e:                          # noqa: BLE001
                with self._lock:
                    self._last_error = f"{type(e).__name__}: {e}"
                time.sleep(1.0)


_SYNC_HUB = _RealtimeSyncHub()


def _valid_webhook_urls(urls: list[str]) -> tuple[list[str], str]:
    clean: list[str] = []
    for u in urls:
        s = (u or "").strip()
        if not s:
            continue
        pu = urllib.parse.urlparse(s)
        if pu.scheme not in ("http", "https") or not pu.netloc:
            return [], f"非法 webhook URL: {s}"
        if s not in clean:
            clean.append(s)
    return clean, ""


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


def _maybe_wxid(val: str) -> str:
    if not val:
        return ""
    if val in ("filehelper",) or val.endswith("@chatroom") or val.startswith(("wxid_", "gh_")):
        return val
    return _resolve_wxid_safe(val) or val


def _pb_fields(buf: bytes) -> list[tuple[int, int, int | bytes]]:
    out, i, n = [], 0, len(buf)
    def rv():
        nonlocal i
        v = s = 0
        while i < n:
            c = buf[i]; i += 1
            v |= (c & 0x7F) << s
            if not (c & 0x80):
                return v
            s += 7
        return v
    while i < n:
        k = rv()
        f, wt = k >> 3, k & 7
        if wt == 0:
            out.append((f, 0, rv()))
        elif wt == 2:
            ln = rv()
            out.append((f, 2, buf[i:i + ln]))
            i += ln
        elif wt == 1:
            i += 8
        elif wt == 5:
            i += 4
        else:
            break
    return out


def _sk_str(raw: bytes) -> str:
    for f, wt, val in _pb_fields(raw):
        if f == 1 and wt == 2 and isinstance(val, bytes):
            return val.decode("utf-8", "replace")
    return ""


def _parse_modcontact_bytes(val: bytes) -> dict:
    c = {"wxid": "", "nickname": "", "remark": "", "py_initial": "",
         "quan_pin": "", "sex": 0, "country": "", "headimg": "", "small_headimg": ""}
    for cf, cwt, cval in _pb_fields(val):
        if cf == 1 and cwt == 2:
            c["wxid"] = _sk_str(cval)  # type: ignore[arg-type]
        elif cf == 2 and cwt == 2:
            c["nickname"] = _sk_str(cval)  # type: ignore[arg-type]
        elif cf == 3 and cwt == 2:
            c["py_initial"] = _sk_str(cval)  # type: ignore[arg-type]
        elif cf == 4 and cwt == 2:
            c["quan_pin"] = _sk_str(cval)  # type: ignore[arg-type]
        elif cf == 5 and cwt == 0:
            c["sex"] = int(cval)  # type: ignore[arg-type]
        elif cf == 10 and cwt == 2:
            c["remark"] = _sk_str(cval)  # type: ignore[arg-type]
        elif cf == 38 and cwt == 2 and isinstance(cval, bytes):
            c["country"] = cval.decode("utf-8", "replace")
        elif cf == 39 and cwt == 2 and isinstance(cval, bytes):
            c["headimg"] = cval.decode("utf-8", "replace")
        elif cf == 40 and cwt == 2 and isinstance(cval, bytes):
            c["small_headimg"] = cval.decode("utf-8", "replace")
    return c


def _parse_modcontacts(resp_b64: str) -> dict[str, dict]:
    import base64 as _b64
    if not resp_b64:
        return {}
    raw = _b64.b64decode(resp_b64)
    contacts: dict[str, dict] = {}
    for f, wt, val in _pb_fields(raw):
        if f != 3 or wt != 2 or not isinstance(val, bytes):
            continue
        c = _parse_modcontact_bytes(val)
        if c["wxid"]:
            contacts[c["wxid"]] = c
    return contacts


def _parse_briefcontacts(resp_b64: str) -> dict[str, dict]:
    import base64 as _b64
    if not resp_b64:
        return {}
    raw = _b64.b64decode(resp_b64)
    contacts: dict[str, dict] = {}
    for f, wt, val in _pb_fields(raw):
        if f != 2 or wt != 2 or not isinstance(val, bytes):
            continue
        for sf, swt, sval in _pb_fields(val):
            if sf == 3 and swt == 2 and isinstance(sval, bytes):
                c = _parse_modcontact_bytes(sval)
                if c["wxid"]:
                    contacts[c["wxid"]] = c
    return contacts


def _pb_varint(v: int) -> bytes:
    b = bytearray()
    while True:
        c = v & 0x7F
        v >>= 7
        if v:
            c |= 0x80
        b.append(c)
        if not v:
            break
    return bytes(b)


def _pb_str_bytes(field: int, s: str) -> bytes:
    eb = s.encode("utf-8")
    return _pb_varint((field << 3) | 2) + _pb_varint(len(eb)) + eb


_FRIENDS_CACHE: dict = {"ts": 0.0, "sock": "", "self_wxid": "", "seq_wx": 0,
                        "seq_cr": 0, "continue": 0, "wxids": [], "info": {}}
_NAME_WARM_STATE = {"ts": 0.0, "running": False, "db_ts": 0.0, "db_names": {}}


def _warm_friends_async():
    now = time.time()
    if _NAME_WARM_STATE["running"] or now - _NAME_WARM_STATE["ts"] < 90.0:
        return
    if not A.available():
        return
    _NAME_WARM_STATE["running"] = True
    _NAME_WARM_STATE["ts"] = now

    def _run():
        try:
            _fetch_friends_via_cgi(detail=True, limit=500, refresh=False)
        except Exception:                                  # noqa: BLE001
            pass
        finally:
            _NAME_WARM_STATE["running"] = False

    threading.Thread(target=_run, name="wxr-name-warm", daemon=True).start()


def _lookup_display_name(wxid: str) -> str:
    s = (wxid or "").strip()
    if not s:
        return ""
    if s == "filehelper":
        return "文件传输助手"
    meta = (_FRIENDS_CACHE.get("info") or {}).get(s)
    if meta:
        name = (meta.get("remark") or meta.get("nickname") or "").strip()
        if name:
            return name
    # 若已配置本地密钥，可安全兜底读一次名字缓存（不阻塞、120s 冷却）
    now = time.time()
    if now - _NAME_WARM_STATE["db_ts"] > 120.0:
        _NAME_WARM_STATE["db_ts"] = now
        try:
            from . import core
            _NAME_WARM_STATE["db_names"] = core.names() or {}
        except (Exception, SystemExit):
            _NAME_WARM_STATE["db_names"] = {}
    db_name = (_NAME_WARM_STATE["db_names"].get(s) or "").strip()
    if db_name:
        return db_name
    _warm_friends_async()
    return ""


def _wxid_kind(u: str) -> str:
    if u.endswith("@chatroom"):
        return "chatroom"
    if u.startswith("gh_"):
        return "official"
    if u in ("filehelper", "weixin", "fmessage", "medianote", "floatbottle", "qmessage", "qqmail", "tmessage", "newsapp"):
        return "system"
    return "friend"


def _fetch_friends_via_cgi(seq_wx: int = 0, seq_cr: int = 0, max_pages: int = 25,
                           detail: bool = True, kind: str = "all",
                           q: str = "", limit: int = 50, refresh: bool = False):
    import base64 as _b64
    sock_key = str(A.sock_path())
    now = time.time()
    use_cache = (not refresh and seq_wx == 0 and seq_cr == 0
                 and _FRIENDS_CACHE["sock"] == sock_key
                 and now - _FRIENDS_CACHE["ts"] < 120.0
                 and _FRIENDS_CACHE["wxids"])
    if use_cache:
        d = _FRIENDS_CACHE
    else:
        d, err = _agent("friends", timeout=40.0, seq_wx=seq_wx, seq_cr=seq_cr, max_pages=max_pages)
        if d is None:
            return None, err
        if seq_wx == 0 and seq_cr == 0:
            prev_info = _FRIENDS_CACHE["info"] if _FRIENDS_CACHE["sock"] == sock_key and not refresh else {}
            _FRIENDS_CACHE.update({
                "ts": now, "sock": sock_key, "self_wxid": d.get("self_wxid", ""),
                "seq_wx": d.get("seq_wx", 0), "seq_cr": d.get("seq_cr", 0),
                "continue": d.get("continue", 0), "wxids": d.get("wxids") or [],
                "info": dict(prev_info),
            })

    wxids = d.get("wxids") or []
    filtered = [u for u in wxids if kind == "all" or _wxid_kind(u) == kind]
    slice_cap = len(filtered) if (q and detail) else min(len(filtered), max(1, limit))
    target_wxids = filtered[:slice_cap] if detail else filtered[:max(1, limit)]

    info_map: dict[str, dict] = _FRIENDS_CACHE["info"] if _FRIENDS_CACHE["sock"] == sock_key else {}
    if detail and target_wxids:
        missing = [u for u in target_wxids if u not in info_map]
        for i in range(0, len(missing), 80):
            batch = missing[i:i + 80]
            req_raw = b"".join(_pb_str_bytes(1, u) for u in batch)
            gd, _ = _agent("rawcgi", timeout=25.0,
                           uri="/cgi-bin/micromsg-bin/batchgetcontactbriefinfo",
                           cmdid=945,
                           req_b64=_b64.b64encode(req_raw).decode(),
                           with_basereq=0)
            parsed = _parse_briefcontacts(gd["resp_b64"]) if (gd and gd.get("resp_b64")) else {}
            if parsed:
                info_map.update(parsed)
            else:
                for j in range(0, len(batch), 20):
                    sub = batch[j:j + 20]
                    gd2, _ = _agent("get_contact", timeout=25.0, wxids=sub)
                    if gd2 and gd2.get("resp_b64"):
                        info_map.update(_parse_modcontacts(gd2["resp_b64"]))

    items = []
    ql = (q or "").strip().lower()
    for u in target_wxids:
        meta = info_map.get(u, {})
        row = {
            "wxid": u,
            "kind": _wxid_kind(u),
            "nickname": meta.get("nickname", ""),
            "remark": meta.get("remark", ""),
            "country": meta.get("country", ""),
            "py_initial": meta.get("py_initial", ""),
            "sex": meta.get("sex", 0),
            "headimg": meta.get("small_headimg") or meta.get("headimg", ""),
        }
        if ql:
            hay = f"{u} {row['nickname']} {row['remark']} {row['py_initial']}".lower()
            if ql not in hay:
                continue
        items.append(row)
        if len(items) >= max(1, limit):
            break

    return {
        "source": "cgi:initcontact+batchgetcontactbriefinfo" if detail else "cgi:initcontact",
        "self_wxid": d.get("self_wxid", ""),
        "seq_wx": d.get("seq_wx", 0),
        "seq_cr": d.get("seq_cr", 0),
        "continue": d.get("continue", 0),
        "total": len(filtered),
        "count": len(items),
        "wxids": [x["wxid"] for x in items],
        "friends": items,
    }, None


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
    """按会话分表 LIKE 搜索（直接走语义层 core.search，与 wxr web 完全解耦）。"""
    from . import core
    return core.search(q, _resolve(chat) if chat else None, float(days), int(limit))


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

    def end_headers(self):
        if CORS_ORIGIN:
            self.send_header("Access-Control-Allow-Origin", CORS_ORIGIN)
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-WXR-Token")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        super().end_headers()

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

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

    def _static_file(self, file_path: pathlib.Path) -> bool:
        if not file_path.is_file():
            return False
        ctype = _STATIC_MIME.get(file_path.suffix.lower(), "application/octet-stream")
        body = file_path.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)
        return True

    def _serve_ui_index(self):
        if UI.is_dir():
            idx = UI / "index.html"
            if idx.is_file():
                return self._html(idx.read_text(encoding="utf-8"))
        elif UI.is_file():
            return self._html(UI.read_text(encoding="utf-8"))
        if _UI_FALLBACK.is_file():
            return self._html(_UI_FALLBACK.read_text(encoding="utf-8"))
        return self._html("<h1>wxr sendapi</h1>")

    def _serve_ui_asset(self, path: str) -> bool:
        if not UI.is_dir():
            return False
        if not path.startswith(("/styles/", "/js/", "/assets/")):
            return False
        rel = path.lstrip("/")
        root = UI.resolve()
        try:
            target = (root / rel).resolve()
            if not target.is_relative_to(root):
                return False
        except Exception:                            # noqa: BLE001
            return False
        return self._static_file(target)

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
        if path in ("/", "/index.html") and self._authed(qs):
            return self._serve_ui_index()
        if self._serve_ui_asset(path):
            return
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
        if path == "/api/friends":
            data, err = _fetch_friends_via_cgi(
                seq_wx=int(qs.get("seq_wx") or 0),
                seq_cr=int(qs.get("seq_cr") or 0),
                max_pages=int(qs.get("max_pages") or 25),
                detail=qs.get("detail", "1") not in ("0", "false", "no"),
                kind=(qs.get("kind") or "all").strip(),
                q=qs.get("q") or "",
                limit=int(qs.get("limit") or 50),
                refresh=qs.get("refresh", "0") in ("1", "true", "yes"),
            )
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            return self._json({"ok": True, **data})
        if path == "/api/contacts/search":
            q = qs.get("q") or qs.get("query") or qs.get("wxid") or ""
            if not q:
                return self._json({"ok": False, "error": "缺 q/query"}, 400)
            return self._call_agent("search_contact", query=q,
                                    op_code=int(qs.get("op_code") or 0),
                                    from_scene=int(qs.get("from_scene") or 1))
        if path == "/api/chatrooms/detail":
            room = _maybe_wxid(qs.get("chatroom") or qs.get("chat") or "")
            if not room:
                return self._json({"ok": False, "error": "缺 chatroom"}, 400)
            return self._call_agent("chatroom", action="info_detail", chatroom=room)
        if path == "/api/sns/timeline":
            return self._call_agent(
                "sns_feed", action="timeline",
                max_id=int(qs.get("max_id") or 0),
                min_filter_id=int(qs.get("min_filter_id") or 0),
                first_page_md5=qs.get("first_page_md5") or "",
                last_request_time=int(qs.get("last_request_time") or 0))
        if path == "/api/sns/userpage":
            u = _maybe_wxid(qs.get("username") or qs.get("wxid") or "")
            return self._call_agent(
                "sns_feed", action="userpage", username=u,
                max_id=int(qs.get("max_id") or 0),
                first_page_md5=qs.get("first_page_md5") or "",
                source=int(qs.get("source") or 0))
        if path == "/api/sns/detail":
            sid = int(qs.get("id") or qs.get("sns_id") or 0)
            if not sid:
                return self._json({"ok": False, "error": "缺 id"}, 400)
            return self._call_agent("sns_feed", action="detail", id=sid,
                                    group_detail=int(qs.get("group_detail") or 0))
        if path == "/api/webhook":
            return self._json({"ok": True, **_WEBHOOK.snapshot(), "sync": _SYNC_HUB.status()})
        if path == "/api/sync/status":
            d, err = _agent("sync_hook", 10.0, enable=1) if qs.get("install") == "1" else (None, None)
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            out = {"ok": True, "agent_alive": A.available(), "hub": _SYNC_HUB.status()}
            if d is not None:
                out["agent"] = d
            return self._json(out)
        if path == "/api/sync/recent":
            since = max(0, int(qs.get("since") or 0))
            limit = max(1, min(100, int(qs.get("limit") or 30)))
            d, err = _agent("sync_poll", 10.0, since=since, timeout_ms=0, limit=limit)
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            if not _SYNC_HUB._self_wxid:
                _SYNC_HUB._resolve_self_wxid()
            events = [_SYNC_HUB._normalize_event(raw) for raw in (d.get("events") or [])]
            return self._json({
                "ok": True,
                "hooked": bool(d.get("hooked")),
                "enabled": bool(d.get("enabled")),
                "seq": int(d.get("seq") or 0),
                "count": len(events),
                "events": events,
            })
        if path == "/api/media/keys":
            from . import media as M
            try:
                keys = M.get_dat_keys(
                    account=(qs.get("account") or None),
                    refresh=(qs.get("refresh") == "1"),
                    allow_agent=True,
                )
                return self._json({"ok": True, **keys})
            except M.MediaError as e:
                return self._json({"ok": False, "error": str(e)}, 400)
        if path == "/api/media/lookup":
            from . import media as M
            md5 = (qs.get("md5") or "").strip()
            if not md5:
                return self._json({"ok": False, "error": "缺 md5"}, 400)
            try:
                return self._json({"ok": True, **M.lookup_media_by_md5(md5, kind=(qs.get("kind") or None))})
            except M.MediaError as e:
                return self._json({"ok": False, "error": str(e)}, 404)
        if path == "/api/media/file":
            from . import media as M
            mpath = qs.get("path", "").strip()
            md5 = qs.get("md5", "").strip()
            svr_id = qs.get("svr_id", "").strip()
            if not mpath and not md5 and not svr_id:
                return self._json({"ok": False, "error": "缺 path / md5 / svr_id"}, 400)
            try:
                if svr_id:
                    out_bytes, meta = M.decode_voice_by_id(svr_id=int(svr_id), write_output=False)
                else:
                    if not mpath and md5:
                        info = M.lookup_media_by_md5(md5, kind=(qs.get("kind") or None))
                        mpath = info["path"]
                    raw_mode = qs.get("raw", "0") in ("1", "true", "yes")
                    out_bytes, meta = M.decode_file(
                        mpath,
                        xor_key=qs.get("xor_key") or None,
                        aes_key=qs.get("aes_key") or None,
                        decode_wxgf=not raw_mode,
                        write_output=False,
                    )
                ctype = _MEDIA_MIME.get(meta.get("format") or "", "application/octet-stream")
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(out_bytes)))
                self.send_header("Cache-Control", "no-store")
                if CORS_ORIGIN:
                    self.send_header("Access-Control-Allow-Origin", CORS_ORIGIN)
                self.end_headers()
                self.wfile.write(out_bytes)
                return
            except M.MediaError as e:
                return self._json({"ok": False, "error": str(e)}, 422)
        return self._json({"ok": False, "error": "无此接口"}, 404)

    def do_DELETE(self):
        try:
            path, qs = self._qs()
            if not self._authed(qs):
                return self._json({"ok": False, "error": "token 不对"}, 401)
            if path == "/api/webhook":
                _WEBHOOK.clear()
                return self._json({"ok": True, **_WEBHOOK.snapshot(), "sync": _SYNC_HUB.status()})
            return self._json({"ok": False, "error": "无此接口"}, 404)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except _CATCH as e:                              # noqa: BLE001
            self._fail(e)

    def _call_agent(self, op: str, timeout: float = 30.0, **params):
        data, err = _agent(op, timeout=timeout, **params)
        if err:
            return self._json({"ok": False, **err}, _http_code(err["code"]))
        return self._json({"ok": True, **data})

    def _sse(self, qs):
        mode = (qs.get("mode") or "auto").strip().lower()
        if mode not in ("auto", "sync", "db"):
            return self._json({"ok": False, "error": f"不支持的 mode: {mode}"}, 400)
        if mode == "sync":
            return self._sse_sync(qs)
        if mode == "auto" and A.available():
            d, err = _agent("sync_hook", 5.0, enable=1)
            if d is not None:
                return self._sse_sync(qs, hook_info=d)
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

    def _sse_sync(self, qs, hook_info=None):
        """免 SQLite 实时消息流：直接接收 wxagent newsync hook 推送。"""
        chat_filter = (qs.get("chat") or "").strip()
        if chat_filter:
            chat_filter = _maybe_wxid(chat_filter)
        limit_s = float(qs.get("seconds", 600))
        if hook_info is None:
            if not A.available():
                return self._json({"ok": False, "code": 7,
                                   "error": f"agent 没在跑（{A.sock_path()} 不存在）"}, 503)
            d, err = _agent("sync_hook", 10.0, enable=1)
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
        else:
            d = hook_info
        sub_q = _SYNC_HUB.subscribe()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        t0 = time.time()
        last_ka = t0
        try:
            self._ev({"type": "hello", "mode": "newsync",
                      "hooked": bool((d or {}).get("hooked")),
                      "seq": int((d or {}).get("seq") or 0),
                      "chat": chat_filter})
            while time.time() - t0 < limit_s:
                try:
                    ev = sub_q.get(timeout=1.0)
                    if chat_filter:
                        if chat_filter not in (ev.get("chat"), ev.get("from_user"), ev.get("to_user")):
                            continue
                    self._ev(ev)
                    last_ka = time.time()
                except queue.Empty:
                    now = time.time()
                    if now - last_ka >= 15.0:
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
                        last_ka = now
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            _SYNC_HUB.unsubscribe(sub_q)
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
                if via not in ("core", "cgi", "auto", "slot", "key"):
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
        body = b
        if path == "/api/friends":
            data, err = _fetch_friends_via_cgi(
                seq_wx=int(b.get("seq_wx") or 0),
                seq_cr=int(b.get("seq_cr") or 0),
                max_pages=int(b.get("max_pages") or 25),
                detail=bool(b.get("detail", True)),
                kind=(b.get("kind") or "all").strip(),
                q=b.get("q") or "",
                limit=int(b.get("limit") or 50),
                refresh=bool(b.get("refresh", False)),
            )
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            return self._json({"ok": True, **data})
        if path == "/api/rawcgi":
            if not body.get("uri"):
                return self._json({"ok": False, "error": "缺 uri"}, 400)
            return self._call_agent(
                "rawcgi", uri=body["uri"], cmdid=int(body.get("cmdid") or 0),
                req_b64=body.get("req_b64") or "",
                with_basereq=int(body.get("with_basereq", 1)),
                scene=int(body.get("scene") or 0))
        if path == "/api/pat":
            patted = _maybe_wxid(body.get("patted") or body.get("to") or body.get("wxid") or "")
            chat = _maybe_wxid(body.get("chat") or patted)
            if not chat or not patted:
                return self._json({"ok": False, "error": "缺 chat 或 patted"}, 400)
            kw = {"chat": chat, "patted": patted}
            if body.get("from"):
                kw["from"] = body["from"]
            if body.get("client_msg_id"):
                kw["client_msg_id"] = body["client_msg_id"]
            if "scene" in body:
                kw["scene"] = int(body["scene"])
            return self._call_agent("pat", **kw)
        if path == "/api/revoke":
            chat = _maybe_wxid(body.get("chat") or body.get("to") or "")
            svr_id = int(body.get("svr_msg_id") or body.get("new_msg_id") or 0)
            if not chat or not svr_id:
                return self._json({"ok": False, "error": "缺 chat 或 svr_msg_id"}, 400)
            kw = {
                "chat": chat, "svr_msg_id": svr_id,
                "local_id": int(body.get("local_id") or 0),
                "create_time": int(body.get("create_time") or 0),
                "batch": 1 if body.get("batch", True) else 0,
            }
            if body.get("from"):
                kw["from"] = body["from"]
            if body.get("client_msg_id"):
                kw["client_msg_id"] = body["client_msg_id"]
            if "scene" in body:
                kw["scene"] = int(body["scene"])
            return self._call_agent("revoke", **kw)
        if path == "/api/friends":
            data, err = _fetch_friends_via_cgi(
                seq_wx=int(qs.get("seq_wx") or 0),
                seq_cr=int(qs.get("seq_cr") or 0),
                max_pages=int(qs.get("max_pages") or 25),
                detail=qs.get("detail", "1") not in ("0", "false", "no"),
                kind=(qs.get("kind") or "all").strip(),
                q=qs.get("q") or "",
                limit=int(qs.get("limit") or 50),
                refresh=qs.get("refresh", "0") in ("1", "true", "yes"),
            )
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            return self._json({"ok": True, **data})
        if path == "/api/contacts/search":
            q = body.get("query") or body.get("q") or body.get("wxid") or ""
            if not q:
                return self._json({"ok": False, "error": "缺 query"}, 400)
            return self._call_agent("search_contact", query=q,
                                    op_code=int(body.get("op_code") or 0),
                                    from_scene=int(body.get("from_scene") or 1))
        if path == "/api/contacts/get":
            wxids = body.get("wxids") or body.get("wxid") or ""
            if isinstance(wxids, list):
                wxids = [_maybe_wxid(x) for x in wxids]
            else:
                wxids = _maybe_wxid(str(wxids))
            if not wxids:
                return self._json({"ok": False, "error": "缺 wxid/wxids"}, 400)
            return self._call_agent(
                "get_contact", wxids=wxids,
                ticket=body.get("ticket") or "",
                chatroom=_maybe_wxid(body.get("chatroom") or ""),
                scene=int(body.get("scene") or 0))
        if path == "/api/contacts/verify":
            wxid = _maybe_wxid(body.get("wxid") or body.get("to") or body.get("value") or "")
            if not wxid:
                return self._json({"ok": False, "error": "缺 wxid"}, 400)
            kw = {
                "wxid": wxid, "action": body.get("action") or "request",
                "ticket": body.get("ticket") or body.get("v4") or "",
                "antispam_ticket": body.get("antispam_ticket") or "",
                "content": body.get("content") or body.get("hello") or "",
                "chatroom": _maybe_wxid(body.get("chatroom") or ""),
                "source_username": body.get("source_username") or "",
                "source_nickname": body.get("source_nickname") or "",
            }
            if "opcode" in body:
                kw["opcode"] = int(body["opcode"])
            if "scene" in body:
                kw["scene"] = int(body["scene"])
            return self._call_agent("verifyuser", **kw)
        if path == "/api/contacts/delete":
            wxid = _maybe_wxid(body.get("wxid") or body.get("to") or "")
            if not wxid:
                return self._json({"ok": False, "error": "缺 wxid"}, 400)
            return self._call_agent("del_contact", wxid=wxid)
        if path == "/api/oplog":
            return self._call_agent(
                "oplog", action=body.get("action") or "",
                cmd_id=int(body.get("cmd_id") or 0),
                cmd_buf_b64=body.get("cmd_buf_b64") or "",
                wxid=_maybe_wxid(body.get("wxid") or ""),
                chatroom=_maybe_wxid(body.get("chatroom") or body.get("chat") or ""),
                topic=body.get("topic") or "",
                display_name=body.get("display_name") or "")
        if path == "/api/chatrooms/create":
            members = [_maybe_wxid(x) for x in (body.get("members") or body.get("wxids") or [])]
            if not members:
                return self._json({"ok": False, "error": "缺 members"}, 400)
            return self._call_agent("chatroom", action="create", members=members,
                                    topic=body.get("topic") or "")
        if path in ("/api/chatrooms/members/add", "/api/chatrooms/members/invite",
                    "/api/chatrooms/members/delete"):
            act = {"add": "add_member", "invite": "invite_member",
                   "delete": "del_member"}[path.rsplit("/", 1)[-1]]
            room = _maybe_wxid(body.get("chatroom") or body.get("chat") or "")
            members = body.get("members") or body.get("wxids") or body.get("wxid") or []
            if isinstance(members, str):
                members = [members]
            members = [_maybe_wxid(x) for x in members]
            if not room or not members:
                return self._json({"ok": False, "error": "缺 chatroom 或 members"}, 400)
            kw = {"action": act, "chatroom": room, "members": members}
            if "scene" in body:
                kw["scene"] = int(body["scene"])
            if "invite_scene" in body:
                kw["invite_scene"] = int(body["invite_scene"])
            if body.get("reason"):
                kw["reason"] = body["reason"]
            return self._call_agent("chatroom", **kw)
        if path == "/api/chatrooms/members/approve":
            room = _maybe_wxid(body.get("chatroom") or body.get("room_name") or "")
            ticket = body.get("ticket") or ""
            if not room or not ticket:
                return self._json({"ok": False, "error": "缺 chatroom 或 ticket"}, 400)
            return self._call_agent(
                "chatroom", action="approve", chatroom=room, ticket=ticket,
                inviter=body.get("inviter") or body.get("inviter_username") or "",
                members=body.get("members") or body.get("wxids") or [])
        if path == "/api/chatrooms/topic":
            room = _maybe_wxid(body.get("chatroom") or body.get("chat") or "")
            topic = body.get("topic") or body.get("name") or ""
            if not room:
                return self._json({"ok": False, "error": "缺 chatroom"}, 400)
            return self._call_agent("chatroom", action="mod_topic", chatroom=room, topic=topic)
        if path == "/api/chatrooms/announcement":
            room = _maybe_wxid(body.get("chatroom") or body.get("chat") or "")
            if not room:
                return self._json({"ok": False, "error": "缺 chatroom"}, 400)
            return self._call_agent(
                "chatroom", action="set_announcement", chatroom=room,
                announcement=body.get("announcement") or body.get("content") or body.get("text") or "",
                xml_content=body.get("xml_content") or "",
                flag=int(body.get("flag", 1)),
                is_save=int(body.get("is_save", 1)))
        if path == "/api/chatrooms/detail":
            room = _maybe_wxid(body.get("chatroom") or body.get("chat") or "")
            if not room:
                return self._json({"ok": False, "error": "缺 chatroom"}, 400)
            return self._call_agent("chatroom", action="info_detail", chatroom=room)
        if path == "/api/sns/timeline":
            return self._call_agent(
                "sns_feed", action="timeline",
                max_id=int(body.get("max_id") or 0),
                min_filter_id=int(body.get("min_filter_id") or 0),
                first_page_md5=body.get("first_page_md5") or "",
                last_request_time=int(body.get("last_request_time") or 0))
        if path == "/api/sns/userpage":
            u = _maybe_wxid(body.get("username") or body.get("wxid") or "")
            return self._call_agent(
                "sns_feed", action="userpage", username=u,
                max_id=int(body.get("max_id") or 0),
                first_page_md5=body.get("first_page_md5") or "",
                source=int(body.get("source") or 0))
        if path == "/api/sns/detail":
            sid = int(body.get("id") or body.get("sns_id") or 0)
            if not sid:
                return self._json({"ok": False, "error": "缺 id"}, 400)
            return self._call_agent("sns_feed", action="detail", id=sid,
                                    group_detail=int(body.get("group_detail") or 0))
        if path == "/api/sns/post":
            text = body.get("text") or body.get("content") or body.get("desc") or ""
            xml = body.get("xml") or ""
            url = body.get("url") or body.get("content_url") or ""
            if not text and not xml and not url:
                return self._json({"ok": False, "error": "缺 text/url/xml"}, 400)
            return self._call_agent(
                "sns_post", text=text, xml=xml, url=url,
                title=body.get("title") or "",
                privacy=int(body.get("privacy") or 0),
                with_users=body.get("with_users") or [],
                client_id=body.get("client_id") or "")
        if path in ("/api/sns/like", "/api/sns/comment"):
            sid = int(body.get("id") or body.get("sns_id") or 0)
            if not sid:
                return self._json({"ok": False, "error": "缺 id"}, 400)
            act = "like" if path.endswith("/like") else (body.get("action") or "comment")
            content = body.get("content") or body.get("text") or ""
            if act == "comment" and not content:
                return self._json({"ok": False, "error": "缺评论 content"}, 400)
            return self._call_agent(
                "sns_comment", id=sid, action=act, content=content,
                parent_id=int(body.get("parent_id") or 0),
                to=body.get("to") or body.get("to_username") or "",
                reply_comment_id=int(body.get("reply_comment_id") or 0),
                source=int(body.get("source") or 0))
        if path == "/api/sns/op":
            sid = int(body.get("id") or body.get("sns_id") or 0)
            if not sid:
                return self._json({"ok": False, "error": "缺 id"}, 400)
            return self._call_agent(
                "sns_op", id=sid, action=body.get("action") or "",
                op_type=int(body.get("op_type") or 0),
                comment_id=int(body.get("comment_id") or 0),
                ext_b64=body.get("ext_b64") or "")
        if path == "/api/finder/call":
            act = body.get("action") or "findersync"
            kw = {"action": act}
            for k in ("userver", "selector", "scene", "key_buf_b64", "finder_username", "username"):
                if k in body:
                    kw[k] = body[k]
            return self._call_agent("finder_biz", **kw)
        if path == "/api/biz/appmsg":
            urls = body.get("urls") or body.get("url") or []
            if isinstance(urls, str):
                urls = [urls]
            if not urls:
                return self._json({"ok": False, "error": "缺 url/urls"}, 400)
            return self._call_agent("finder_biz", action="batchgetappmsg", urls=urls,
                                    scene=int(body.get("scene") or 0),
                                    subscene=int(body.get("subscene") or 0))
        if path == "/api/webhook":
            raw_urls = body.get("urls")
            if raw_urls is None and "url" in body:
                u = body.get("url")
                raw_urls = [u] if isinstance(u, str) else (u or [])
            if isinstance(raw_urls, str):
                raw_urls = [x for x in raw_urls.split(",") if x.strip()]
            clean_urls = None
            if raw_urls is not None:
                clean_urls, bad = _valid_webhook_urls(list(raw_urls))
                if bad:
                    return self._json({"ok": False, "error": bad}, 400)
            secret = body.get("secret") if "secret" in body else None
            self_echo = bool(body["self_echo"]) if "self_echo" in body else None
            _WEBHOOK.configure(urls=clean_urls, secret=secret, self_echo=self_echo)
            if _WEBHOOK.enabled():
                _SYNC_HUB.ensure_started()
            return self._json({"ok": True, **_WEBHOOK.snapshot(), "sync": _SYNC_HUB.status()})
        if path == "/api/webhook/test":
            raw_urls = body.get("urls")
            if raw_urls is None and "url" in body:
                u = body.get("url")
                raw_urls = [u] if isinstance(u, str) else (u or [])
            if isinstance(raw_urls, str):
                raw_urls = [x for x in raw_urls.split(",") if x.strip()]
            clean_urls = None
            if raw_urls is not None:
                clean_urls, bad = _valid_webhook_urls(list(raw_urls))
                if bad:
                    return self._json({"ok": False, "error": bad}, 400)
            elif not _WEBHOOK.enabled():
                return self._json({"ok": False, "error": "未配置 webhook URL，也未传 url"}, 400)
            sec = body.get("secret") if "secret" in body else None
            results = _WEBHOOK.send_test(urls_override=clean_urls, secret_override=sec)
            all_ok = bool(results) and all(r.get("ok") for r in results)
            return self._json({"ok": all_ok, "results": results, **_WEBHOOK.snapshot()})
        if path == "/api/sync/hook":
            enable = bool(body.get("enable", True))
            d, err = _agent("sync_hook", 15.0, enable=1 if enable else 0)
            if err:
                return self._json({"ok": False, **err}, _http_code(err["code"]))
            if enable:
                _SYNC_HUB.ensure_started()
            return self._json({"ok": True, **(d or {}), "hub": _SYNC_HUB.status()})
        if path == "/api/media/keys":
            from . import media as M
            try:
                aes_key = (body.get("aes_key") or "").strip()
                xor_key_raw = body.get("xor_key")
                if aes_key or xor_key_raw is not None:
                    cur = M.load_cached_dat_keys(body.get("account") or None)
                    if xor_key_raw is not None and xor_key_raw != "":
                        xk = M._parse_xor_key(xor_key_raw)
                        cur["xor_key"] = xk
                        cur["xor_hex"] = f"{xk:02x}"
                    if aes_key:
                        cur["aes_key"] = aes_key
                        cur["aes_key16"] = M.normalize_aes_key16(aes_key).decode("latin-1")
                    cur["source"] = "manual"
                    p = M.save_cached_dat_keys(cur, account=(body.get("account") or None))
                    keys = M.get_dat_keys(account=(body.get("account") or None), allow_agent=False)
                    return self._json({"ok": True, "saved": str(p), **keys})
                keys = M.get_dat_keys(
                    account=(body.get("account") or None),
                    refresh=bool(body.get("refresh")),
                    allow_agent=True,
                )
                return self._json({"ok": True, **keys})
            except M.MediaError as e:
                return self._json({"ok": False, "error": str(e)}, 400)
        if path == "/api/media/inspect":
            from . import media as M
            mpath = (body.get("path") or "").strip()
            b64 = (body.get("data_b64") or "").strip()
            if not mpath and not b64:
                return self._json({"ok": False, "error": "缺 path 或 data_b64"}, 400)
            try:
                if mpath:
                    return self._json({"ok": True, **M.inspect_file(mpath)})
                raw = base64.b64decode(b64)
                hdr = M.parse_dat_v2_header(raw)
                info = {"size": len(raw), "sha256": hashlib.sha256(raw).hexdigest(),
                        "head_hex": raw[:16].hex()}
                if hdr:
                    info["container"] = f"dat_v{hdr['version']}"
                    info.update(hdr)
                else:
                    info["container"] = "plain"
                    info["format"] = M.detect_format(raw)
                    if info["format"] == "wxgf" or M.is_wxgf(raw):
                        info["format"] = "wxgf"
                        info["wxgf"] = M.get_wxgf_info(raw)
                return self._json({"ok": True, **info})
            except (M.MediaError, ValueError) as e:
                return self._json({"ok": False, "error": str(e)}, 422)
        if path == "/api/media/lookup":
            from . import media as M
            md5 = (body.get("md5") or "").strip()
            if not md5:
                return self._json({"ok": False, "error": "缺 md5"}, 400)
            try:
                return self._json({"ok": True, **M.lookup_media_by_md5(md5, kind=(body.get("kind") or None))})
            except M.MediaError as e:
                return self._json({"ok": False, "error": str(e)}, 404)
        if path == "/api/media/decode":
            from . import media as M
            mpath = (body.get("path") or "").strip()
            md5 = (body.get("md5") or "").strip()
            svr_id = body.get("svr_id")
            b64 = (body.get("data_b64") or "").strip()
            if not mpath and not md5 and svr_id is None and not b64:
                return self._json({"ok": False, "error": "缺 path / md5 / svr_id / data_b64"}, 400)
            try:
                decode_wxgf = bool(body.get("decode_wxgf", True))
                xor_k = body.get("xor_key")
                aes_k = body.get("aes_key")
                write_out = body.get("write_output")
                out_path = body.get("out_path") or None
                if svr_id is not None:
                    if write_out is None:
                        write_out = True
                    out_bytes, meta = M.decode_voice_by_id(
                        svr_id=int(svr_id),
                        out_path=out_path,
                        write_output=bool(write_out),
                    )
                    ret_b64 = bool(body.get("return_b64", False))
                else:
                    if not mpath and md5:
                        info = M.lookup_media_by_md5(md5, kind=(body.get("kind") or None))
                        mpath = info["path"]
                    if mpath:
                        if write_out is None:
                            write_out = True
                        out_bytes, meta = M.decode_file(
                            mpath,
                            out_path=out_path,
                            xor_key=xor_k if xor_k != "" else None,
                            aes_key=aes_k or None,
                            decode_wxgf=decode_wxgf,
                            write_output=bool(write_out),
                        )
                        ret_b64 = bool(body.get("return_b64", False))
                    else:
                        raw = base64.b64decode(b64)
                        out_bytes, meta = M.decode_media_bytes(
                            raw,
                            xor_key=xor_k if xor_k != "" else None,
                            aes_key=aes_k or None,
                            decode_wxgf=decode_wxgf,
                        )
                        meta["input_size"] = len(raw)
                        meta["output_size"] = len(out_bytes)
                        meta["sha256"] = hashlib.sha256(out_bytes).hexdigest()
                        if write_out or out_path:
                            ext = M._EXT_MAP.get(meta.get("format") or "", ".bin")
                            dst = pathlib.Path(os.path.expanduser(str(out_path))) if out_path else M.cache_dir() / f"{meta['sha256'][:16]}{ext}"
                            dst.parent.mkdir(parents=True, exist_ok=True)
                            dst.write_bytes(out_bytes)
                            meta["output"] = str(dst)
                        ret_b64 = bool(body.get("return_b64", True))
                meta["mime"] = _MEDIA_MIME.get(meta.get("format") or "", "application/octet-stream")
                if ret_b64:
                    meta["output_b64"] = base64.b64encode(out_bytes).decode("ascii")
                return self._json({"ok": True, **meta})
            except (M.MediaError, ValueError) as e:
                return self._json({"ok": False, "error": str(e)}, 422)
        return self._json({"ok": False, "error": "无此接口"}, 404)


def serve(host="127.0.0.1", port=8779, token="", webhook="", webhook_secret="",
          webhook_self_echo=False, cors="", ui_path=""):
    global TOKEN, CORS_ORIGIN, UI
    TOKEN = token or os.environ.get("WXR_TOKEN", "")
    cors_val = cors or os.environ.get("WXR_CORS_ORIGIN", "")
    if not cors_val and os.environ.get("WXR_CORS", "") in ("1", "true", "yes"):
        cors_val = "*"
    CORS_ORIGIN = cors_val
    if ui_path:
        UI = pathlib.Path(ui_path)
    wh_raw = webhook or os.environ.get("WXR_WEBHOOK", "")
    wh_sec = webhook_secret or os.environ.get("WXR_WEBHOOK_SECRET", "")
    wh_echo = bool(webhook_self_echo or os.environ.get("WXR_WEBHOOK_SELF_ECHO", "") in ("1", "true", "yes"))
    if wh_raw:
        urls, bad = _valid_webhook_urls([x for x in wh_raw.split(",") if x.strip()])
        if bad:
            raise SystemExit(bad)
        _WEBHOOK.configure(urls=urls, secret=wh_sec, self_echo=wh_echo)
    srv = ThreadingHTTPServer((host, port), H)
    srv.daemon_threads = True
    print(f"wxr sendapi（收发协议）→ http://{host}:{port}  (agent socket: {A.sock_path()})", flush=True)
    if TOKEN:
        print("已启用 token（X-WXR-Token / ?token=）", flush=True)
    if CORS_ORIGIN:
        print(f"已启用 CORS → {CORS_ORIGIN}", flush=True)
    if _WEBHOOK.enabled():
        print(f"已启用 webhook → {', '.join(_WEBHOOK.snapshot()['urls'])}", flush=True)
        _SYNC_HUB.ensure_started()
    d, err = _agent("ping", 3.0)
    print("agent: " + ("在跑 pid=%s 微信 %s" % (d.get("pid"), d.get("version")) if d
                       else f"未就绪 → {err['error']}"), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        _SYNC_HUB.stop()
        srv.server_close()


def main(argv=None):
    p = argparse.ArgumentParser(description="微信收发与协议服务（默认 127.0.0.1:8779）")
    p.add_argument("--host", default=os.environ.get("WXR_SENDAPI_HOST") or "127.0.0.1")
    p.add_argument("--port", type=int, default=int(os.environ.get("WXR_SENDAPI_PORT") or 8779))
    p.add_argument("--token", default="", help="留空=不校验（只绑本机时通常不需要）")
    p.add_argument("--webhook", default="", help="收到新消息时异步 POST JSON 到该 URL（逗号分隔可多个）")
    p.add_argument("--webhook-secret", default="", help="可选 HMAC-SHA256 签名密钥（X-WXR-Signature）")
    p.add_argument("--webhook-self-echo", action="store_true", help="也推送自己发出的消息")
    p.add_argument("--cors", nargs="?", const="*", default="", help="启用 CORS（默认 *，方便独立前端跨端口联调）")
    p.add_argument("--ui", default="", help="覆盖控制台 HTML 路径（也可用 WXR_SENDAPI_UI）")
    a = p.parse_args(argv)
    serve(a.host, a.port, a.token, a.webhook, a.webhook_secret, a.webhook_self_echo, a.cors, a.ui)


if __name__ == "__main__":
    try:
        main()
    except Exception:                                # noqa: BLE001
        traceback.print_exc()
        raise SystemExit(1)
