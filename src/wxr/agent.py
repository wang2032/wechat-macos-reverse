"""进程内 agent 客户端：跟 build/wxagent.dylib 的 AF_UNIX socket 说话。

设计见 docs/SEND_DESIGN.md。要点：
  * socket 在微信容器 tmp 里（注入进程的 NSTemporaryDirectory()），路径可用
    WXR_AGENT_SOCK 覆盖，便于换账号/换机器。
  * 一行一个 JSON 请求，一行一个 JSON 响应；带 id 以便乱序时丢弃陈包。
  * 只做「发」，读路径仍然走 SQLCipher 直读（更稳、不需要微信在跑）。
"""

from __future__ import annotations

import json
import os
import pathlib
import socket
import tempfile
import time
import uuid

CONTAINER_TMP = pathlib.Path.home() / "Library/Containers/com.tencent.xinWeChat/Data/tmp"


class AgentError(RuntimeError):
    def __init__(self, msg: str, code: int = -1):
        super().__init__(msg)
        self.code = code


def _can_connect(p: pathlib.Path) -> bool:
    if not p.exists():
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.3)
    try:
        s.connect(str(p))
        return True
    except OSError:
        return False
    finally:
        s.close()


def sock_path() -> pathlib.Path:
    env = os.environ.get("WXR_AGENT_SOCK")
    if env:
        return pathlib.Path(env)
    cands = [
        CONTAINER_TMP / "wxagent.sock",
        pathlib.Path(tempfile.gettempdir()) / "wxagent.sock",
    ]
    for p in cands:
        if _can_connect(p):
            return p
    existing = [p for p in cands if p.exists()]
    if existing:
        return max(existing, key=lambda p: p.stat().st_mtime)
    return cands[0]


def call(op: str, timeout: float = 20.0, **params) -> dict:
    """发一条请求，返回 data 字典。socket 不在 = 微信没起 / agent 没注入。"""
    path = sock_path()
    if not path.exists():
        raise AgentError(f"agent 没在跑（{path} 不存在）：微信需要重启且 dylib 已注入", 7)
    req = {"id": uuid.uuid4().hex[:8], "op": op}
    req.update({k: v for k, v in params.items() if v is not None})
    line = (json.dumps(req, ensure_ascii=False) + "\n").encode()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        try:
            s.connect(str(path))
        except OSError as e:
            raise AgentError(f"连不到 agent（{path}：{e}）：微信需要重启或重新注入", 7) from e
        s.sendall(line)
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    finally:
        s.close()
    if not buf.strip():
        raise AgentError("agent 没回话（可能卡在主线程）", 5)
    try:
        msg = json.loads(buf.split(b"\n")[0].decode())
    except Exception as e:
        raise AgentError(f"响应不是 JSON：{buf[:200]!r}（{e}）", 5)
    if not msg.get("ok"):
        d = msg.get("data") or {}
        err = d.get("error") or d.get("err") or "失败"
        raise AgentError(err, int(msg.get("code") or 5))
    return msg.get("data") or {}


def available() -> bool:
    return sock_path().exists()


def ping(timeout: float = 5.0) -> dict:
    return call("ping", timeout)


def status(timeout: float = 20.0) -> dict:
    return call("status", timeout)


def locate(timeout: float = 20.0) -> dict:
    return call("locate", timeout)


def tree(timeout: float = 20.0) -> dict:
    return call("tree", timeout)


def log(timeout: float = 5.0) -> dict:
    return call("log", timeout)


def resolve(timeout: float = 20.0) -> dict:
    """动态解析当前版本微信的 ChatInputView / Send 实现地址。"""
    return call("resolve", timeout)


def hook(timeout: float = 20.0) -> dict:
    """在活体 ChatInputView 上安装影子虚表 hook，捕获运行期发送调用。"""
    return call("hook", timeout)


def capture(timeout: float = 5.0) -> dict:
    """读取 hook 捕获到的 Qt 元调用记录。"""
    return call("capture", timeout)


def send(chat: str, text: str, dry: bool = False, action: int = 0,
         switch_chat: bool = False, timeout: float = 30.0,
         via: str | None = "core", wxid: str | None = None) -> dict:
    """发送。默认 via=core 走底层 Core SendText 直发（无 UI 层，不切窗口/不碰界面）；
    仓库内仍保留 via=slot / key / auto 作为可选回退方案。
    """
    return call("send", timeout, chat=chat or "", text=text, dry=dry,
                action=action, switch_chat=switch_chat, via=via, wxid=wxid)


# ── Batch 1: Raw-PB CGI / 拍一拍 / 消息撤回 ──
def rawcgi(uri: str, cmdid: int = 0, req_b64: str = "", with_basereq: bool = True,
           scene: int = 0, timeout: float = 30.0) -> dict:
    return call("rawcgi", timeout, uri=uri, cmdid=cmdid, req_b64=req_b64,
                with_basereq=with_basereq, scene=scene)


def pat(chat: str, patted: str, from_wxid: str = "", client_msg_id: str = "",
        scene: int | None = None, timeout: float = 30.0) -> dict:
    kw: dict = {"chat": chat, "patted": patted}
    if from_wxid:
        kw["from"] = from_wxid
    if client_msg_id:
        kw["client_msg_id"] = client_msg_id
    if scene is not None:
        kw["scene"] = scene
    return call("pat", timeout, **kw)


def revoke(chat: str, svr_msg_id: int, local_id: int = 0, create_time: int = 0,
           from_wxid: str = "", client_msg_id: str = "", batch: bool = True,
           scene: int | None = None, timeout: float = 30.0) -> dict:
    kw: dict = {"chat": chat, "svr_msg_id": int(svr_msg_id),
                "local_id": int(local_id), "create_time": int(create_time),
                "batch": 1 if batch else 0}
    if from_wxid:
        kw["from"] = from_wxid
    if client_msg_id:
        kw["client_msg_id"] = client_msg_id
    if scene is not None:
        kw["scene"] = scene
    return call("revoke", timeout, **kw)


# ── Batch 2: 好友 / 联系人 / Oplog / 群管理 ──
def search_contact(query: str, op_code: int = 0, from_scene: int = 1,
                   timeout: float = 30.0) -> dict:
    return call("search_contact", timeout, query=query, op_code=op_code, from_scene=from_scene)


def get_contact(wxids: list[str] | str, ticket: str = "", chatroom: str = "",
                scene: int = 0, timeout: float = 30.0) -> dict:
    return call("get_contact", timeout, wxids=wxids, ticket=ticket,
                chatroom=chatroom, scene=scene)


def verify_user(wxid: str, action: str = "request", ticket: str = "",
                antispam_ticket: str = "", content: str = "",
                scene: int | None = None, opcode: int | None = None,
                chatroom: str = "", timeout: float = 30.0) -> dict:
    kw: dict = {"wxid": wxid, "action": action, "ticket": ticket,
                "antispam_ticket": antispam_ticket, "content": content,
                "chatroom": chatroom}
    if scene is not None:
        kw["scene"] = scene
    if opcode is not None:
        kw["opcode"] = opcode
    return call("verifyuser", timeout, **kw)


def del_contact(wxid: str, timeout: float = 30.0) -> dict:
    return call("del_contact", timeout, wxid=wxid)


def oplog(action: str = "", cmd_id: int = 0, cmd_buf_b64: str = "",
          timeout: float = 30.0, **extra) -> dict:
    return call("oplog", timeout, action=action, cmd_id=cmd_id,
                cmd_buf_b64=cmd_buf_b64, **extra)


def chatroom(action: str, chatroom: str = "", members: list[str] | str = (),
             timeout: float = 30.0, **extra) -> dict:
    return call("chatroom", timeout, action=action, chatroom=chatroom,
                members=list(members) if isinstance(members, (list, tuple)) else members,
                **extra)


# ── Batch 3: 朋友圈 / 视频号 / 公众号 ──
def sns_post(text: str = "", xml: str = "", url: str = "", title: str = "",
             privacy: int = 0, with_users: list[str] | str = (),
             client_id: str = "", timeout: float = 30.0) -> dict:
    return call("sns_post", timeout, text=text, xml=xml, url=url, title=title,
                privacy=privacy,
                with_users=list(with_users) if isinstance(with_users, (list, tuple)) else with_users,
                client_id=client_id)


def sns_comment(sns_id: int, action: str = "like", content: str = "",
                parent_id: int = 0, to_username: str = "",
                reply_comment_id: int = 0, source: int = 0,
                timeout: float = 30.0) -> dict:
    return call("sns_comment", timeout, id=int(sns_id), action=action,
                content=content, parent_id=int(parent_id),
                to=to_username, reply_comment_id=int(reply_comment_id),
                source=source)


def sns_op(sns_id: int, action: str = "", op_type: int = 0,
           comment_id: int = 0, ext_b64: str = "",
           timeout: float = 30.0) -> dict:
    return call("sns_op", timeout, id=int(sns_id), action=action,
                op_type=op_type, comment_id=int(comment_id), ext_b64=ext_b64)


def sns_timeline(max_id: int = 0, min_filter_id: int = 0,
                 first_page_md5: str = "", last_request_time: int = 0,
                 timeout: float = 30.0) -> dict:
    return call("sns_feed", timeout, action="timeline", max_id=int(max_id),
                min_filter_id=int(min_filter_id),
                first_page_md5=first_page_md5,
                last_request_time=int(last_request_time))


def sns_userpage(username: str = "", max_id: int = 0,
                 first_page_md5: str = "", source: int = 0,
                 timeout: float = 30.0) -> dict:
    return call("sns_feed", timeout, action="userpage", username=username,
                max_id=int(max_id), first_page_md5=first_page_md5, source=source)


def sns_detail(sns_id: int, group_detail: int = 0,
               timeout: float = 30.0) -> dict:
    return call("sns_feed", timeout, action="detail", id=int(sns_id),
                group_detail=group_detail)


def finder_biz(action: str, timeout: float = 30.0, **extra) -> dict:
    return call("finder_biz", timeout, action=action, **extra)


def friends(seq_wx: int = 0, seq_cr: int = 0, max_pages: int = 25,
            timeout: float = 40.0) -> dict:
    """不读本地 SQLite，直接通过底层 InitContact CGI 拉取全量好友/群 wxid。"""
    return call("friends", timeout, seq_wx=int(seq_wx), seq_cr=int(seq_cr),
                max_pages=int(max_pages))


# ── Batch 4: 免 SQLite 实时消息拦截 (NewSync Hook) ──
def sync_hook(enable: bool = True, timeout: float = 15.0) -> dict:
    return call("sync_hook", timeout, enable=1 if enable else 0)


def sync_poll(since: int = 0, timeout_ms: int = 20000, limit: int = 50) -> dict:
    t = max(timeout_ms / 1000.0 + 6.0, 10.0)
    return call("sync_poll", t, since=int(since), timeout_ms=int(timeout_ms), limit=int(limit))


def dat_keys(timeout: float = 10.0) -> dict:
    """从运行中的微信 AccountContext 提取 .dat V2 XOR 与 AES 密钥。"""
    return call("dat_keys", timeout)


def wait_ready(timeout: float = 30.0) -> bool:
    """等 agent 起来；微信启动时 dylib 会晚一点就绪。"""
    end = time.time() + timeout
    while time.time() < end:
        try:
            call("ping", 1.0)
            return True
        except Exception:
            time.sleep(0.3)
    return False
