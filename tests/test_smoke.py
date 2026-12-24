"""冒烟测试：不需要微信在跑，也不需要密钥。

覆盖：包能导入、配置解析、CLI 子命令齐、pipeline 模块存在。
只用标准库（unittest），所以 `python3 -m unittest` 就能跑，不需要装 pytest。

    PYTHONPATH=src python3 -m unittest discover -s tests -v
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))

import wxr  # noqa: E402
from wxr import config  # noqa: E402


class ConfigCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(config._CACHE.update, cfg=None, path=None)
        for k in ("WXR_CONFIG", "WXR_ACCOUNT", "WXR_DB_KEY", "WXR_STATE"):
            os.environ.pop(k, None)
        config._CACHE.update(cfg=None, path=None)

    def test_env_override(self):
        os.environ["WXR_CONFIG"] = os.path.join(self.tmp.name, "c.json")
        os.environ["WXR_ACCOUNT"] = "wxid_test"
        os.environ["WXR_DB_KEY"] = "ab" * 32
        config._CACHE.update(cfg=None, path=None)
        self.assertEqual(config.account(), "wxid_test")
        self.assertEqual(config.key(), "ab" * 32)
        self.assertEqual(config.dbdir().name, "db_storage")
        self.assertTrue(str(config.dbdir()).endswith("xwechat_files/wxid_test/db_storage"))

    def test_missing_config_gives_hint(self):
        os.environ["WXR_CONFIG"] = os.path.join(self.tmp.name, "none.json")
        config._CACHE.update(cfg=None, path=None)
        with self.assertRaises(SystemExit) as ctx:
            config.account()
        self.assertIn("wxr init", str(ctx.exception))


class LayoutCase(unittest.TestCase):
    def test_version(self):
        self.assertTrue(wxr.__version__)

    def test_import_every_module(self):
        for name in ("wx", "zstd", "core", "llm", "notify", "watcher", "daily",
                     "autoreply", "digest", "chatquery", "make_skill", "cli"):
            __import__(f"wxr.{name}")
        __import__("wxr.web.server")

    def test_pipelines_exist(self):
        for name in ("export", "build_export", "gen_html", "gen_moments",
                     "serve", "persona_build", "persona_gen", "viz"):
            self.assertTrue((SRC / "wxr/pipeline" / f"{name}.py").exists(), name)

    def test_assets(self):
        self.assertTrue((SRC / "wxr/web/ui.html").exists())
        self.assertTrue((SRC / "wxr/templates/skill.example.md").exists())


class CliCase(unittest.TestCase):
    def test_help_lists_commands(self):
        env = {"PYTHONPATH": str(SRC), "PATH": "/usr/bin:/bin"}
        out = subprocess.run([sys.executable, "-m", "wxr.cli", "--help"],
                             capture_output=True, text=True, cwd=ROOT, env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        for cmd in ("init", "status", "chats", "messages", "search", "export",
                    "html", "persona", "ask", "digest", "skill", "web"):
            self.assertIn(cmd, out.stdout)

    def test_status_without_config(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        os.environ["WXR_CONFIG"] = os.path.join(tmp.name, "none.json")
        for k in ("WXR_ACCOUNT", "WXR_DB_KEY"):
            os.environ.pop(k, None)
        config._CACHE.update(cfg=None, path=None)
        from wxr.cli import main
        self.assertEqual(main(["status"]), 0)
        config._CACHE.update(cfg=None, path=None)


if __name__ == "__main__":
    unittest.main()


# ── agent 客户端（不连微信：只测错误路径）─────────────────────────────────

class AgentCase(unittest.TestCase):
    def test_missing_socket_is_code7(self):
        from wxr import agent as A
        old = os.environ.get("WXR_AGENT_SOCK")
        os.environ["WXR_AGENT_SOCK"] = "/tmp/wxr-no-such.sock"
        try:
            with self.assertRaises(A.AgentError) as cm:
                A.call("ping", 0.5)
            self.assertEqual(cm.exception.code, 7)
            self.assertFalse(A.available())
        finally:
            if old is None:
                os.environ.pop("WXR_AGENT_SOCK", None)
            else:
                os.environ["WXR_AGENT_SOCK"] = old

    def test_stale_socket_is_code7(self):
        import socket as _sock
        from wxr import agent as A
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        dead = os.path.join(tmp.name, "dead.sock")
        s = _sock.socket(_sock.AF_UNIX, _sock.SOCK_STREAM)
        s.bind(dead)
        s.close()  # 留下死 socket 文件，模拟微信重启前的残留
        old = os.environ.get("WXR_AGENT_SOCK")
        os.environ["WXR_AGENT_SOCK"] = dead
        try:
            with self.assertRaises(A.AgentError) as cm:
                A.call("ping", 0.5)
            self.assertEqual(cm.exception.code, 7)
        finally:
            if old is None:
                os.environ.pop("WXR_AGENT_SOCK", None)
            else:
                os.environ["WXR_AGENT_SOCK"] = old

    def test_dry_send_never_touches_wechat(self):
        from wxr import core
        r = core.send("文件传输助手", "hello", dry=True)
        self.assertTrue(r["ok"])
        self.assertEqual(r["via"], "dry")


if __name__ == "__main__":
    unittest.main()


# ── 收发服务（起真服务器，不依赖 agent / 密钥）────────────────────────────

class SendApiCase(unittest.TestCase):
    _saved_env = None

    @classmethod
    def setUpClass(cls):
        import os
        import threading
        from http.server import ThreadingHTTPServer
        from wxr import sendapi
        # 不读本机真实配置，保证这两条用例跟环境无关
        # 同时把 agent socket 指到不存在的路径：否则本机真注入了 wxagent 时这些用例会被干扰
        cls._saved_env = {k: os.environ.get(k)
                          for k in ("WXR_CONFIG", "WXR_ACCOUNT", "WXR_DB_KEY", "WXR_AGENT_SOCK")}
        os.environ["WXR_CONFIG"] = "/nonexistent/wxr-test-config.json"
        os.environ["WXR_AGENT_SOCK"] = "/nonexistent/wxr-agent-test.sock"
        os.environ.pop("WXR_ACCOUNT", None)
        os.environ.pop("WXR_DB_KEY", None)
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
        cls.srv.daemon_threads = True
        cls.port = cls.srv.server_address[1]
        cls.th = threading.Thread(target=cls.srv.serve_forever, daemon=True)
        cls.th.start()

    @classmethod
    def tearDownClass(cls):
        import os
        cls.srv.shutdown()
        cls.srv.server_close()
        for k, v in (cls._saved_env or {}).items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    def _req(self, path, body=None):
        import json as _j
        import urllib.request as _u
        url = f"http://127.0.0.1:{self.port}{path}"
        data = None if body is None else _j.dumps(body).encode()
        req = _u.Request(url, data=data, headers={"Content-Type": "application/json"})
        try:
            with _u.urlopen(req, timeout=5) as r:
                return r.status, _j.loads(r.read() or b"{}")
        except _u.HTTPError as e:
            return e.code, _j.loads(e.read() or b"{}")

    def test_health_reports_agent_down(self):
        code, j = self._req("/health")
        self.assertEqual(code, 200)
        self.assertFalse(j["ok"])
        self.assertEqual(j["agent"]["code"], 7)
        self.assertTrue(j["sock"].endswith(".sock"))   # 路径来自 WXR_AGENT_SOCK（测试里指向不存在的位置）

    def test_contacts_without_key_is_409(self):
        code, j = self._req("/api/contacts?q=test")
        self.assertEqual(code, 409)
        self.assertFalse(j["ok"])
        self.assertIn("hint", j)

    def test_chats_without_key_is_409(self):
        code, j = self._req("/api/chats")
        self.assertEqual(code, 409)
        self.assertFalse(j["ok"])

    def test_search_without_key_is_409(self):
        code, j = self._req("/api/search?q=test")
        self.assertEqual(code, 409)
        self.assertFalse(j["ok"])

    def test_unknown_route_is_404(self):
        code, j = self._req("/api/nope")
        self.assertEqual(code, 404)
        self.assertFalse(j["ok"])

    def test_send_without_agent_is_503(self):
        code, j = self._req("/api/send", {"chat": "文件传输助手", "text": "hi", "dry": True})
        self.assertEqual(code, 503)
        self.assertEqual(j["code"], 7)
        self.assertFalse(j["ok"])

    def test_send_requires_fields(self):
        code, j = self._req("/api/send", {"chat": "", "text": ""})
        self.assertEqual(code, 400)

    def test_send_rejects_bad_via(self):
        code, j = self._req("/api/send", {"chat": "filehelper", "text": "hi", "via": "bogus"})
        self.assertEqual(code, 400)
        self.assertFalse(j["ok"])

    def test_resolve_without_agent_is_503(self):
        code, j = self._req("/api/resolve")
        self.assertEqual(code, 503)
        self.assertEqual(j["code"], 7)

    def test_messages_without_key_is_json_409(self):
        # wxr 的 ConfigError 继承 SystemExit：HTTP 层必须转成 409，而不是把连接掐断
        code, j = self._req("/api/messages?chat=filehelper")
        self.assertEqual(code, 409)
        self.assertIn("ConfigError", j["error"])

    def test_console_page_served(self):
        import urllib.request as _u
        with _u.urlopen(f"http://127.0.0.1:{self.port}/", timeout=5) as r:
            html = r.read().decode()
        self.assertIn("wxr · 收发", html)
        self.assertIn("/api/send", html)


if __name__ == "__main__":
    unittest.main()


# ── 全链路：假 agent（不碰微信），验证 /api/send 的协议与回执字段 ──────────

class FakeAgentCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import json as _j
        import os
        import socket
        import tempfile
        import threading
        from http.server import ThreadingHTTPServer
        from wxr import sendapi

        cls.dir = tempfile.mkdtemp()
        cls.sock = os.path.join(cls.dir, "wxagent.sock")
        cls.srv_unix = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        cls.srv_unix.bind(cls.sock)
        cls.srv_unix.listen(8)
        cls.stop = False

        def loop():
            while not cls.stop:
                try:
                    conn, _ = cls.srv_unix.accept()
                except OSError:
                    return
                with conn:
                    buf = b""
                    while b"\n" not in buf:
                        d = conn.recv(4096)
                        if not d:
                            break
                        buf += d
                    req = _j.loads(buf.split(b"\n")[0] or b"{}")
                    op = req.get("op")
                    data = {"pid": 4242, "version": "4.2.0", "object_ready": True,
                            "core_ok": True, "via": req.get("via") or "slot",
                            "req_wxid": req.get("wxid"),
                            "chars": len(req.get("text") or "")}
                    conn.sendall((_j.dumps({"id": req.get("id"), "ok": True,
                                            "code": 0, "data": data}) + "\n").encode())

        threading.Thread(target=loop, daemon=True).start()

        cls.old = os.environ.get("WXR_AGENT_SOCK")
        os.environ["WXR_AGENT_SOCK"] = cls.sock
        cls.http = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
        cls.http.daemon_threads = True
        cls.port = cls.http.server_address[1]
        threading.Thread(target=cls.http.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        import os
        cls.stop = True
        cls.http.shutdown()
        cls.http.server_close()
        cls.srv_unix.close()
        if cls.old is None:
            os.environ.pop("WXR_AGENT_SOCK", None)
        else:
            os.environ["WXR_AGENT_SOCK"] = cls.old

    def _req(self, path, body=None):
        import json as _j
        import urllib.request as _u
        data = None if body is None else _j.dumps(body).encode()
        req = _u.Request(f"http://127.0.0.1:{self.port}{path}", data=data,
                         headers={"Content-Type": "application/json"})
        try:
            with _u.urlopen(req, timeout=10) as r:
                return r.status, _j.loads(r.read() or b"{}")
        except _u.HTTPError as e:
            return e.code, _j.loads(e.read() or b"{}")

    def test_health_ok_through_fake_agent(self):
        code, j = self._req("/health")
        self.assertEqual(code, 200)
        self.assertTrue(j["ok"])
        self.assertEqual(j["agent"]["pid"], 4242)

    def test_send_goes_through_agent_and_reports_receipt(self):
        code, j = self._req("/api/send", {"chat": "filehelper", "text": "hello"})
        self.assertEqual(code, 200)
        self.assertTrue(j["ok"])
        self.assertEqual(j["via"], "core")
        self.assertEqual(j["req_wxid"], "filehelper")
        self.assertEqual(j["chars"], 5)
        self.assertIn("receipt", j)          # 没密钥 → None，但字段必须在
        self.assertIsNone(j["receipt"])

    def test_send_core_via_passes_wxid_and_resolve_works(self):
        code, j = self._req("/api/resolve")
        self.assertEqual(code, 200)
        self.assertTrue(j["ok"])
        self.assertTrue(j["core_ok"])
        code2, j2 = self._req("/api/send", {"chat": "filehelper", "text": "ping", "via": "slot"})
        self.assertEqual(code2, 200)
        self.assertEqual(j2["via"], "slot")

    def test_dry_send_skips_receipt(self):
        code, j = self._req("/api/send", {"chat": "x", "text": "y", "dry": True})
        self.assertEqual(code, 200)
        self.assertNotIn("receipt", j)

    def test_agent_resolve_hook_capture_and_switch_chat(self):
        from wxr import agent as A
        d1 = A.resolve()
        self.assertEqual(d1["pid"], 4242)
        d2 = A.hook()
        self.assertEqual(d2["pid"], 4242)
        d3 = A.capture()
        self.assertEqual(d3["pid"], 4242)
        d4 = A.send("文件传输助手", "hi", switch_chat=True)
        self.assertEqual(d4["via"], "core")
        self.assertEqual(d4["chars"], 2)
        d5 = A.send("文件传输助手", "hi", switch_chat=True, via="slot")
        self.assertEqual(d5["via"], "slot")


if __name__ == "__main__":
    unittest.main()


class SseCase(unittest.TestCase):
    """全局 SSE：会话活跃 → 推 activity，正文晚到 → pending 窗口补推 message。

    stub 掉 core，避免依赖本机账号与真实微信。
    """

    def test_global_stream_pushes_message_after_pending(self):
        import json as _j
        import threading
        import time as _t
        import urllib.request as _u
        from http.server import ThreadingHTTPServer
        from wxr import core, sendapi

        state = {"ts": 1, "ids": [1]}
        fakes = {
            "session_rows": lambda: [{"username": "u1@chatroom", "last_ts": state["ts"],
                                      "unread": 0, "summary": "hi"}],
            "messages": lambda u, limit=20, **kw: [
                {"id": i, "ts": 100 + i, "from": "a", "mine": False,
                 "text": "t%d" % i, "type": "文本"} for i in state["ids"]],
            "names": lambda: {"u1@chatroom": "测试群"},
        }
        saved = {k: getattr(core, k) for k in fakes}
        try:
            for k, v in fakes.items():
                setattr(core, k, v)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
            srv.daemon_threads = True
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            got = []

            def read():
                req = _u.Request("http://127.0.0.1:%d/api/events?seconds=6" % port)
                with _u.urlopen(req, timeout=12) as r:
                    for raw in r:
                        line = raw.decode().strip()
                        if line.startswith("data: "):
                            got.append(_j.loads(line[6:]))

            th = threading.Thread(target=read, daemon=True)
            th.start()
            _t.sleep(2.2)
            state.update(ts=2, ids=[1, 2])
            th.join(timeout=10)
            srv.shutdown()
            srv.server_close()

            kinds = [e["type"] for e in got]
            self.assertIn("hello", kinds)
            self.assertIn("backfill", kinds)
            self.assertIn("activity", kinds)
            self.assertIn("message", kinds, "正文必须在 pending 窗口内补推")
            msg = [e for e in got if e["type"] == "message"][0]
            self.assertEqual(msg["chat"], "u1@chatroom")
            self.assertEqual(msg["kind"], "文本")   # 消息自带 type 不能顶掉事件 type
        finally:
            for k, v in saved.items():
                setattr(core, k, v)
