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
