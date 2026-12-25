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
        self.assertIn("/js/app.js", html)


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

        cls.sync_events = []
        cls.sync_seq = 0
        def handle_conn(conn):
            import time as _t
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
                        "core_ok": True, "cgi_ok": True, "self_wxid": "wxid_self",
                        "via": req.get("via") or "slot",
                        "echo_op": op,
                        "echo_action": req.get("action"),
                        "echo_req": req,
                        "req_wxid": req.get("wxid"),
                        "chars": len(req.get("text") or "")}
                if op == "sync_hook":
                    data.update({"hooked": True, "enabled": True, "seq": cls.sync_seq})
                elif op == "sync_poll":
                    since = int(req.get("since") or 0)
                    t_ms = min(int(req.get("timeout_ms") or 500), 1000)
                    end_t = _t.time() + t_ms / 1000.0
                    while cls.sync_seq <= since and _t.time() < end_t and not cls.stop:
                        _t.sleep(0.05)
                    evs = [e for e in list(cls.sync_events) if e["seq"] > since]
                    data.update({"hooked": True, "enabled": True,
                                 "seq": cls.sync_seq, "count": len(evs), "events": evs})
                elif op == "friends":
                    data.update({"self_wxid": "wxid_self", "seq_wx": 1, "seq_cr": 1,
                                 "continue": 0, "count": 2,
                                 "wxids": ["wxid_alice", "123@chatroom"]})
                elif op == "rawcgi" and req.get("uri") == "/cgi-bin/micromsg-bin/batchgetcontactbriefinfo":
                    import base64 as _b64
                    def _pv(v):
                        b=bytearray()
                        while True:
                            c=v&0x7f;v>>=7
                            if v: c|=0x80
                            b.append(c)
                            if not v: break
                        return bytes(b)
                    def _ps(f, s): eb=s.encode(); return _pv((f<<3)|2)+_pv(len(eb))+eb
                    def _pm(f, m): return _pv((f<<3)|2)+_pv(len(m))+m
                    mc = _pm(1, _ps(1, "wxid_alice")) + _pm(2, _ps(1, "Alice")) + _pm(10, _ps(1, "测试好友"))
                    item = _ps(1, "wxid_alice") + _pm(3, mc)
                    data["resp_b64"] = _b64.b64encode(_pm(2, item)).decode()
                conn.sendall((_j.dumps({"id": req.get("id"), "ok": True,
                                        "code": 0, "data": data}) + "\n").encode())

        def loop():
            while not cls.stop:
                try:
                    conn, _ = cls.srv_unix.accept()
                except OSError:
                    return
                threading.Thread(target=handle_conn, args=(conn,), daemon=True).start()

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
        from wxr import sendapi
        cls.stop = True
        sendapi._SYNC_HUB.stop()
        sendapi._WEBHOOK.clear()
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

    def test_cgi_batch1_2_3_http_and_agent_ops(self):
        from wxr import agent as A
        # Batch 1: rawcgi, pat, revoke
        c, j = self._req("/api/rawcgi", {"uri": "/cgi-bin/micromsg-bin/sendpat", "cmdid": 849})
        self.assertEqual((c, j["echo_op"]), (200, "rawcgi"))
        c, j = self._req("/api/pat", {"chat": "123@chatroom", "patted": "wxid_a"})
        self.assertEqual((c, j["echo_op"], j["echo_req"]["patted"]), (200, "pat", "wxid_a"))
        c, j = self._req("/api/revoke", {"chat": "filehelper", "svr_msg_id": 999888777})
        self.assertEqual((c, j["echo_op"], j["echo_req"]["svr_msg_id"]), (200, "revoke", 999888777))

        # Batch 2: contact search/get/verify/delete + chatroom management
        c, j = self._req("/api/contacts/search", {"query": "alice"})
        self.assertEqual((c, j["echo_op"], j["echo_req"]["query"]), (200, "search_contact", "alice"))
        c, j = self._req("/api/contacts/get", {"wxids": ["wxid_1", "wxid_2"]})
        self.assertEqual((c, j["echo_op"]), (200, "get_contact"))
        c, j = self._req("/api/contacts/verify", {"wxid": "v3_abc", "action": "accept", "ticket": "v4_tk"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "verifyuser", "accept"))
        c, j = self._req("/api/contacts/delete", {"wxid": "wxid_dead"})
        self.assertEqual((c, j["echo_op"], j["echo_req"]["wxid"]), (200, "del_contact", "wxid_dead"))
        c, j = self._req("/api/oplog", {"action": "mod_chatroom_topic", "chatroom": "1@chatroom", "topic": "New"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "oplog", "mod_chatroom_topic"))

        for path, body, want_act in [
            ("/api/chatrooms/create", {"members": ["wxid_1", "wxid_2"], "topic": "Room"}, "create"),
            ("/api/chatrooms/members/add", {"chatroom": "1@chatroom", "members": ["wxid_3"]}, "add_member"),
            ("/api/chatrooms/members/invite", {"chatroom": "1@chatroom", "members": ["wxid_3"]}, "invite_member"),
            ("/api/chatrooms/members/delete", {"chatroom": "1@chatroom", "members": ["wxid_3"]}, "del_member"),
            ("/api/chatrooms/members/approve", {"chatroom": "1@chatroom", "ticket": "tk", "inviter": "wxid_i"}, "approve"),
            ("/api/chatrooms/topic", {"chatroom": "1@chatroom", "topic": "NewTitle"}, "mod_topic"),
            ("/api/chatrooms/announcement", {"chatroom": "1@chatroom", "announcement": "hi"}, "set_announcement"),
            ("/api/chatrooms/detail", {"chatroom": "1@chatroom"}, "info_detail"),
        ]:
            c, j = self._req(path, body)
            self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "chatroom", want_act))

        # Batch 3: SNS + Finder + Biz
        c, j = self._req("/api/sns/post", {"text": "hello moments"})
        self.assertEqual((c, j["echo_op"], j["echo_req"]["text"]), (200, "sns_post", "hello moments"))
        c, j = self._req("/api/sns/like", {"id": 1234567890})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_comment", "like"))
        c, j = self._req("/api/sns/comment", {"id": 1234567890, "content": "nice"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_comment", "comment"))
        c, j = self._req("/api/sns/op", {"id": 1234567890, "action": "delete"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_op", "delete"))
        c, j = self._req("/api/sns/timeline")
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_feed", "timeline"))
        c, j = self._req("/api/sns/userpage?username=wxid_u")
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_feed", "userpage"))
        c, j = self._req("/api/sns/detail?id=1234567890")
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "sns_feed", "detail"))
        c, j = self._req("/api/finder/call", {"action": "finderinit"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "finder_biz", "finderinit"))
        c, j = self._req("/api/biz/appmsg", {"url": "https://mp.weixin.qq.com/s/test"})
        self.assertEqual((c, j["echo_op"], j["echo_action"]), (200, "finder_biz", "batchgetappmsg"))
        # Validation checks return 400
        self.assertEqual(self._req("/api/sns/comment", {"id": 123})[0], 400)
        self.assertEqual(self._req("/api/chatrooms/create", {})[0], 400)
        self.assertEqual(A.rawcgi("/cgi-bin/micromsg-bin/sendpat", 849)["echo_op"], "rawcgi")

        c, j = self._req("/api/friends?kind=friend&detail=0")
        self.assertEqual((c, j["count"], j["wxids"]), (200, 1, ["wxid_alice"]))
        c, j = self._req("/api/friends?kind=friend&detail=1&q=%E6%B5%8B%E8%AF%95&refresh=1")
        self.assertEqual((c, j["count"], j["wxids"], j["friends"][0]["remark"]), (200, 1, ["wxid_alice"], "测试好友"))
        c, j = self._req("/api/send", {"chat": "filehelper", "text": "cgi", "via": "cgi"})
        self.assertEqual((c, j["via"]), (200, "cgi"))

    def test_newsync_webhook_and_keyless_sse(self):
        import hashlib
        import hmac
        import json as _j
        import threading
        import time as _t
        import urllib.request as _u
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        received = []
        done_ev = threading.Event()

        class HookReceiver(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n)
                sig = self.headers.get("X-WXR-Signature") or ""
                received.append((sig, raw, _j.loads(raw.decode())))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"ok")
                done_ev.set()

        wh_srv = ThreadingHTTPServer(("127.0.0.1", 0), HookReceiver)
        wh_port = wh_srv.server_address[1]
        threading.Thread(target=wh_srv.serve_forever, daemon=True).start()
        try:
            # 1) Reject bad URL
            c, _ = self._req("/api/webhook", {"url": "ftp://bad"})
            self.assertEqual(c, 400)

            # 2) Configure webhook + HMAC secret
            secret = "s3cret_wh"
            c, j = self._req("/api/webhook", {
                "url": f"http://127.0.0.1:{wh_port}/hook",
                "secret": secret,
            })
            self.assertEqual(c, 200)
            self.assertTrue(j["enabled"])
            self.assertTrue(j["has_secret"])

            # 3) Subscribe keyless SSE (?mode=sync)
            sse_events = []

            def read_sse():
                req = _u.Request(f"http://127.0.0.1:{self.port}/api/events?mode=sync&seconds=2.5")
                with _u.urlopen(req, timeout=8) as r:
                    for raw in r:
                        line = raw.decode().strip()
                        if line.startswith("data: "):
                            sse_events.append(_j.loads(line[6:]))

            th = threading.Thread(target=read_sse, daemon=True)
            th.start()
            _t.sleep(0.3)

            # 4) Emit fake newsync incoming AddMsg from FakeAgent
            type(self).sync_seq += 1
            type(self).sync_events.append({
                "seq": type(self).sync_seq,
                "msg_id": 1001,
                "new_msg_id": 888777666555,
                "msg_seq": 1,
                "msg_type": 1,
                "create_time": 1798100000,
                "from_user": "wxid_alice",
                "to_user": "wxid_self",
                "sender": "wxid_alice",
                "text": "hello keyless push",
                "raw_content": "hello keyless push",
                "push_content": "Alice: hello keyless push",
            })

            self.assertTrue(done_ev.wait(timeout=5.0), "webhook did not receive newsync message")
            th.join(timeout=5.0)

            # Verify HMAC signature and payload
            sig, raw, body = received[0]
            want_sig = "sha256=" + hmac.new(secret.encode(), raw, hashlib.sha256).hexdigest()
            self.assertEqual(sig, want_sig)
            self.assertEqual(body["source"], "newsync")
            self.assertEqual(body["chat"], "wxid_alice")
            self.assertEqual(body["text"], "hello keyless push")
            self.assertEqual(body["kind"], "文本")
            self.assertEqual(body["chat_name"], "测试好友")
            self.assertEqual(body["sender_name"], "测试好友")
            self.assertFalse(body["mine"])

            # 4.5) Test POST /api/webhook/test
            c, tj = self._req("/api/webhook/test", {})
            self.assertEqual(c, 200)
            self.assertTrue(tj["ok"])
            self.assertEqual(tj["results"][0]["status"], 200)
            self.assertGreaterEqual(len(received), 2)
            self.assertEqual(received[-1][2]["type"], "test")

            # Verify keyless SSE received hello + message
            self.assertTrue(any(e.get("type") == "hello" and e.get("mode") == "newsync" for e in sse_events))
            msgs = [e for e in sse_events if e.get("type") == "message"]
            self.assertTrue(msgs)
            self.assertEqual(msgs[0]["text"], "hello keyless push")

            # 5) Check GET & DELETE /api/webhook
            c, j = self._req("/api/webhook")
            self.assertEqual(c, 200)
            self.assertGreaterEqual(j["stats"]["sent"], 1)

            del_req = _u.Request(f"http://127.0.0.1:{self.port}/api/webhook", method="DELETE")
            with _u.urlopen(del_req, timeout=5) as r:
                dj = _j.loads(r.read())
            self.assertFalse(dj["enabled"])
            self.assertEqual(dj["urls"], [])

            # 6) Check non-blocking GET /api/sync/recent
            c, rj = self._req("/api/sync/recent?since=0&limit=10")
            self.assertEqual(c, 200)
            self.assertTrue(rj["ok"])
            self.assertGreaterEqual(rj["count"], 1)
            self.assertEqual(rj["events"][-1]["text"], "hello keyless push")
        finally:
            wh_srv.shutdown()
            wh_srv.server_close()


if __name__ == "__main__":
    unittest.main()


class SseCase(unittest.TestCase):
    """全局 SSE：会话活跃 → 推 activity，正文晚到 → pending 窗口补推 message。

    stub 掉 core，避免依赖本机账号与真实微信。
    """

    def test_global_stream_pushes_message_after_pending(self):
        import json as _j
        import os
        import threading
        import time as _t
        import urllib.request as _u
        from http.server import ThreadingHTTPServer
        from wxr import core, sendapi

        old_sock = os.environ.get("WXR_AGENT_SOCK")
        os.environ["WXR_AGENT_SOCK"] = "/tmp/nonexistent_wxr_sse_test.sock"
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
            if old_sock is None:
                os.environ.pop("WXR_AGENT_SOCK", None)
            else:
                os.environ["WXR_AGENT_SOCK"] = old_sock
            for k, v in saved.items():
                setattr(core, k, v)


class ProjectDecouplingCase(unittest.TestCase):
    def test_sendapi_and_cli_do_not_depend_on_web_server(self):
        self.assertNotIn("web.server", (SRC / "wxr/sendapi.py").read_text())
        self.assertNotIn("from .web.server", (SRC / "wxr/cli.py").read_text())
        from wxr import core
        self.assertTrue(callable(core.search))

    def test_sendapi_and_web_run_independently_on_separate_ports(self):
        import threading
        import urllib.request as _u
        from http.server import ThreadingHTTPServer
        from wxr import sendapi
        from wxr.web import server as web_server

        old_cors = sendapi.CORS_ORIGIN
        sendapi.CORS_ORIGIN = "*"
        s1 = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
        s2 = ThreadingHTTPServer(("127.0.0.1", 0), web_server.H)
        s1.daemon_threads = True
        s2.daemon_threads = True
        p1, p2 = s1.server_address[1], s2.server_address[1]
        self.assertNotEqual(p1, p2)
        threading.Thread(target=s1.serve_forever, daemon=True).start()
        threading.Thread(target=s2.serve_forever, daemon=True).start()
        try:
            with _u.urlopen(f"http://127.0.0.1:{p1}/", timeout=5) as r1:
                html1 = r1.read().decode()
                self.assertIn("wxr · 微信收发服务", html1)
                self.assertEqual(r1.headers.get("Access-Control-Allow-Origin"), "*")
            with _u.urlopen(f"http://127.0.0.1:{p2}/", timeout=5) as r2:
                html2 = r2.read().decode()
                self.assertNotEqual(html1, html2)
                self.assertEqual(r2.headers.get("Access-Control-Allow-Origin"), "*")
            req = _u.Request(f"http://127.0.0.1:{p1}/api/send", method="OPTIONS")
            with _u.urlopen(req, timeout=5) as ro:
                self.assertEqual(ro.status, 204)
                self.assertEqual(ro.headers.get("Access-Control-Allow-Origin"), "*")
            with _u.urlopen(f"http://127.0.0.1:{p1}/styles/main.css", timeout=5) as rc:
                self.assertEqual(rc.status, 200)
                self.assertIn("text/css", rc.headers.get("Content-Type", ""))
            with _u.urlopen(f"http://127.0.0.1:{p1}/js/catalog.js", timeout=5) as rj:
                self.assertEqual(rj.status, 200)
                self.assertIn("javascript", rj.headers.get("Content-Type", ""))
                js_body = rj.read().decode()
                self.assertIn("/api/rawcgi", js_body)
                self.assertIn("/api/webhook", js_body)
            with self.assertRaises(_u.HTTPError) as ctx:
                _u.urlopen(f"http://127.0.0.1:{p1}/styles/../../cli.py", timeout=5)
            self.assertEqual(ctx.exception.code, 404)
            ctx.exception.close()
        finally:
            sendapi.CORS_ORIGIN = old_cors
            s1.shutdown()
            s1.server_close()
            s2.shutdown()
            s2.server_close()


class McpBridgeCase(unittest.TestCase):
    def test_mcp_is_decoupled_from_core_wx_agent_and_web(self):
        src = (SRC / "wxr/mcp.py").read_text()
        for mod in ("from . import core", "from . import wx", "from . import agent", "web.server"):
            self.assertNotIn(mod, src)

    def test_mcp_profiles_allowlist_and_end_to_end_call(self):
        import json as _j
        import socket
        import threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from wxr import mcp, sendapi

        # Fake unix agent backing sendapi
        sock_path = pathlib.Path(tempfile.mkdtemp()) / "fake_mcp_agent.sock"
        srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv_sock.bind(str(sock_path))
        srv_sock.listen(8)
        stop_flag = {"stop": False}
        seen_ops = []

        def accept_loop():
            while not stop_flag["stop"]:
                try:
                    srv_sock.settimeout(0.2)
                    conn, _ = srv_sock.accept()
                except Exception:
                    continue
                with conn:
                    line = b""
                    while not line.endswith(b"\n"):
                        ch = conn.recv(4096)
                        if not ch:
                            break
                        line += ch
                    if not line:
                        continue
                    req = _j.loads(line.decode())
                    op = req.get("op")
                    seen_ops.append((op, req))
                    if op == "ping":
                        data = {"pid": 1234, "version": "4.2.2"}
                    elif op == "resolve":
                        data = {"ok": True, "core_live": True, "cgi_ok": True, "self_wxid": "wxid_self"}
                    elif op == "sync_hook":
                        data = {"hooked": True, "seq": 1}
                    elif op == "sync_poll":
                        data = {
                            "hooked": True,
                            "enabled": True,
                            "seq": 1,
                            "events": [{
                                "seq": 1, "msg_id": 10, "new_msg_id": 999111, "msg_seq": 1,
                                "msg_type": 1, "create_time": 1798100100,
                                "from_user": "wxid_bob", "to_user": "wxid_self",
                                "sender": "wxid_bob", "text": "hi mcp",
                            }],
                        }
                    elif op == "send":
                        data = {"via": "core", "wxid": req.get("wxid") or req.get("chat"), "dry": req.get("dry")}
                    else:
                        data = {"echo": op}
                    conn.sendall((_j.dumps({"id": req["id"], "ok": True, "code": 0, "data": data}) + "\n").encode())

        threading.Thread(target=accept_loop, daemon=True).start()
        old_sock = os.environ.get("WXR_AGENT_SOCK")
        os.environ["WXR_AGENT_SOCK"] = str(sock_path)
        http_srv = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
        http_srv.daemon_threads = True
        port = http_srv.server_address[1]
        threading.Thread(target=http_srv.serve_forever, daemon=True).start()

        try:
            base_url = f"http://127.0.0.1:{port}"
            cfg_ro = mcp.McpConfig(base_url=base_url, profile="readonly")
            cfg_ast = mcp.McpConfig(base_url=base_url, profile="assistant", allow_chats=["filehelper"])
            cfg_full = mcp.McpConfig(base_url=base_url, profile="full")

            # initialize + tools/list per profile
            init_resp = mcp.handle_jsonrpc(cfg_ast, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
            self.assertEqual(init_resp["result"]["serverInfo"]["name"], "wxr-wechat-mcp")
            self.assertIsNone(mcp.handle_jsonrpc(cfg_ast, {"jsonrpc": "2.0", "method": "notifications/initialized"}))

            ro_names = [t["name"] for t in mcp.handle_jsonrpc(cfg_ro, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]]
            ast_names = [t["name"] for t in mcp.handle_jsonrpc(cfg_ast, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]]
            full_names = [t["name"] for t in mcp.handle_jsonrpc(cfg_full, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]]
            self.assertNotIn("wx_send_text", ro_names)
            self.assertIn("wx_send_text", ast_names)
            self.assertNotIn("wx_chatroom_manage", ast_names)
            self.assertIn("wx_raw_cgi", full_names)

            # wx_recent_events works end-to-end
            ev_resp = mcp.handle_jsonrpc(cfg_ro, {
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": {"name": "wx_recent_events", "arguments": {"since": 0, "limit": 10}},
            })
            self.assertFalse(ev_resp["result"]["isError"])
            ev_data = _j.loads(ev_resp["result"]["content"][0]["text"])
            self.assertEqual(ev_data["events"][0]["text"], "hi mcp")

            # allowlist allows filehelper, blocks other chats
            ok_send = mcp.handle_jsonrpc(cfg_ast, {
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": {"name": "wx_send_text", "arguments": {"chat": "filehelper", "text": "ping", "dry": True}},
            })
            self.assertFalse(ok_send["result"]["isError"])
            bad_send = mcp.handle_jsonrpc(cfg_ast, {
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": {"name": "wx_send_text", "arguments": {"chat": "wxid_stranger", "text": "ping"}},
            })
            self.assertTrue(bad_send["result"]["isError"])
            self.assertIn("白名单", bad_send["result"]["content"][0]["text"])

            # resources/list + resources/read
            res_list = mcp.handle_jsonrpc(cfg_ast, {"jsonrpc": "2.0", "id": 6, "method": "resources/list"})
            self.assertEqual(len(res_list["result"]["resources"]), 2)
            res_cap = mcp.handle_jsonrpc(cfg_ast, {
                "jsonrpc": "2.0", "id": 7, "method": "resources/read",
                "params": {"uri": "wxr://capabilities"},
            })
            cap_json = _j.loads(res_cap["result"]["contents"][0]["text"])
            self.assertEqual(cap_json["allow_chats"], ["filehelper"])

            # wx_webhook get allowed in assistant, set blocked in assistant, allowed in full
            wh_get = mcp.handle_jsonrpc(cfg_ast, {
                "jsonrpc": "2.0", "id": 8, "method": "tools/call",
                "params": {"name": "wx_webhook", "arguments": {"action": "get"}},
            })
            self.assertFalse(wh_get["result"]["isError"])
            wh_set_blocked = mcp.handle_jsonrpc(cfg_ast, {
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": {"name": "wx_webhook", "arguments": {"action": "set", "url": "http://127.0.0.1:9000/hook"}},
            })
            self.assertTrue(wh_set_blocked["result"]["isError"])

            # stdio CLI subprocess smoke (--print-config + stdio initialize)
            p = subprocess.run([sys.executable, "-m", "wxr.mcp", "--print-config"],
                               env={**os.environ, "PYTHONPATH": str(SRC)}, capture_output=True, text=True)
            self.assertEqual(p.returncode, 0)
            self.assertIn("mcpServers", p.stdout)
        finally:
            stop_flag["stop"] = True
            http_srv.shutdown()
            http_srv.server_close()
            srv_sock.close()
            if sock_path.exists():
                sock_path.unlink()
            if old_sock is None:
                os.environ.pop("WXR_AGENT_SOCK", None)
            else:
                os.environ["WXR_AGENT_SOCK"] = old_sock


class MediaCase(unittest.TestCase):
    """独立验证 .dat (V1/V2/经典 XOR) 解密、VoiceOpus -> WAV、:8779 媒体接口与 MCP 工具。"""

    def test_dat_v2_v1_and_xor_roundtrip(self):
        from wxr import media
        # Synthetic JPEG (2048 bytes: JPEG SOI + body + JPEG EOI FF D9)
        fake_jpg = b"\xff\xd8\xff\xe0" + bytes((i * 37) & 0xFF for i in range(2042)) + b"\xff\xd9"
        key = "abc123def4567890fedcba0987654321"
        v2 = media.encrypt_dat_v2_bytes(fake_jpg, xor_key=0xED, aes_key=key, aes_size=1024, xor_size=600, version=2)
        hdr = media.parse_dat_v2_header(v2)
        self.assertEqual(hdr["version"], 2)
        self.assertEqual(hdr["aes_size"], 1024)
        self.assertEqual(hdr["xor_size"], 600)
        self.assertEqual(hdr["mid_size"], len(fake_jpg) - 1024 - 600)

        # Should auto-detect xor_key=0xed from FF D9 trailer even without passing xor_key
        out, meta = media.decode_dat_bytes(v2, aes_key=key)
        self.assertEqual(out, fake_jpg)
        self.assertEqual(meta["container"], "dat_v2")
        self.assertEqual(meta["format"], "jpeg")
        self.assertEqual(meta["xor_key"], 0xED)

        # V1 container roundtrip
        v1 = media.encrypt_dat_v2_bytes(fake_jpg, xor_key=0x5A, aes_key=key, aes_size=1024, version=1)
        out1, meta1 = media.decode_dat_bytes(v1, xor_key=0x5A, aes_key=key)
        self.assertEqual(out1, fake_jpg)
        self.assertEqual(meta1["container"], "dat_v1")

        # Classic 1-byte XOR PNG roundtrip (no key given -> auto-inferred)
        fake_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + b"\x11\x22\x33\x44" * 8
        xor_png = bytes(b ^ 0xA7 for b in fake_png)
        out_png, meta_png = media.decode_dat_bytes(xor_png)
        self.assertEqual(out_png, fake_png)
        self.assertEqual(meta_png["format"], "png")
        self.assertEqual(meta_png["xor_key"], 0xA7)

    def test_voice_opus_roundtrip_if_wechat_installed(self):
        from wxr import media
        if media.multimedia_dylib_path() is None:
            self.skipTest("MultiMediaDyn.framework not installed")
        import ctypes
        mm = media._load_multimedia_dyn()
        enc = mm.VoiceOpus_Encode
        enc.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        enc.restype = ctypes.c_int
        ctx = mm.VoiceOpus_Create()
        self.assertTrue(ctx)
        try:
            self.assertEqual(mm.VoiceOpus_Init(ctx, 24000, 1, 64000, 0), 0)
            pcm = (ctypes.c_int16 * 960)(*([800, -800] * 480))
            pkt = ctypes.create_string_buffer(4096)
            plen = ctypes.c_int(0)
            self.assertEqual(enc(ctx, pcm, 1920, pkt, 4096, ctypes.byref(plen)), 0)
            blob = pkt.raw[: plen.value]
        finally:
            mm.VoiceOpus_Destroy(ctx)

        wav, wmeta = media.voice_opus_to_wav(blob)
        self.assertTrue(wav.startswith(b"RIFF"))
        self.assertEqual(wmeta["format"], "wav")
        self.assertEqual(wmeta["sample_rate"], 24000)
        self.assertGreater(wmeta["pcm_bytes"], 0)

        # Also verify self-healing SKP_Silk_SDK resolver inside MultiMediaDyn
        silk_fns = media.resolve_silk_functions()
        self.assertGreater(silk_fns["get_size_off"], 0)
        self.assertGreater(silk_fns["init_off"], 0)
        self.assertGreater(silk_fns["decode_off"], 0)
        sz = ctypes.c_int(0)
        self.assertEqual(silk_fns["get_size"](ctypes.byref(sz)), 0)
        self.assertGreater(sz.value, 4096)

    def test_sendapi_media_endpoints_and_mcp_tool(self):
        import base64 as _b64
        import json as _j
        import pathlib as _p
        import tempfile
        import threading
        import urllib.parse as _up
        import urllib.request as _u
        from http.server import ThreadingHTTPServer
        from wxr import mcp, media, sendapi

        with tempfile.TemporaryDirectory() as td:
            td_p = _p.Path(td)
            old_cfg = os.environ.get("WXR_CONFIG")
            old_state = os.environ.get("WXR_STATE")
            os.environ["WXR_CONFIG"] = str(td_p / "config.json")
            os.environ["WXR_STATE"] = str(td_p / "state")
            fake_jpg = b"\xff\xd8\xff\xe0" + bytes(range(256)) * 5 + b"\xff\xd9"
            key = "0123456789abcdef0123456789abcdef"
            dat_blob = media.encrypt_dat_v2_bytes(fake_jpg, xor_key=0xC3, aes_key=key, aes_size=512)
            dat_path = td_p / "sample.dat"
            dat_path.write_bytes(dat_blob)
            out_path = td_p / "decoded.jpg"

            srv = ThreadingHTTPServer(("127.0.0.1", 0), sendapi.H)
            srv.daemon_threads = True
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                base = f"http://127.0.0.1:{port}"
                # 1) Save keys via POST /api/media/keys
                req_k = _u.Request(
                    f"{base}/api/media/keys",
                    data=_j.dumps({"aes_key": key, "xor_key": "c3"}).encode(),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with _u.urlopen(req_k, timeout=5) as r:
                    kj = _j.loads(r.read())
                self.assertTrue(kj["ok"])
                self.assertTrue(kj["has_aes_key"])
                self.assertEqual(kj["xor_hex"], "c3")

                # 2) GET /api/media/file returns raw decoded JPEG bytes
                with _u.urlopen(f"{base}/api/media/file?path={_up.quote(str(dat_path))}", timeout=5) as r:
                    self.assertEqual(r.headers.get("Content-Type"), "image/jpeg")
                    self.assertEqual(r.read(), fake_jpg)

                # 3) MCP wx_decode_media (readonly profile) decodes path & writes output
                cfg_ro = mcp.McpConfig(base_url=base, profile="readonly")
                ro_names = [t["name"] for t in mcp.allowed_tools(cfg_ro)]
                self.assertIn("wx_decode_media", ro_names)
                resp = mcp.execute_tool(cfg_ro, "wx_decode_media", {
                    "action": "decode",
                    "data_b64": _b64.b64encode(dat_blob).decode(),
                    "return_b64": True,
                })
                self.assertTrue(resp["ok"])
                self.assertEqual(resp["format"], "jpeg")
                self.assertEqual(_b64.b64decode(resp["output_b64"]), fake_jpg)

                # Inspect via MCP
                ins = mcp.execute_tool(cfg_ro, "wx_decode_media", {
                    "action": "inspect",
                    "path": str(dat_path),
                })
                self.assertTrue(ins["ok"])
                self.assertEqual(ins["container"], "dat_v2")
                self.assertEqual(ins["inferred_xor_hex"], "c3")

                # CLI decode roundtrip
                _, cli_meta = media.decode_file(str(dat_path), out_path=out_path)
                self.assertEqual(cli_meta["format"], "jpeg")
                self.assertEqual(out_path.read_bytes(), fake_jpg)

                # Lookup missing parameter returns 400
                with self.assertRaises(_u.HTTPError) as ctx_err:
                    _u.urlopen(f"{base}/api/media/lookup", timeout=5)
                self.assertEqual(ctx_err.exception.code, 400)
            finally:
                srv.shutdown()
                srv.server_close()
                if old_cfg is None:
                    os.environ.pop("WXR_CONFIG", None)
                else:
                    os.environ["WXR_CONFIG"] = old_cfg
                if old_state is None:
                    os.environ.pop("WXR_STATE", None)
                else:
                    os.environ["WXR_STATE"] = old_state
