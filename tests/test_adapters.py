import contextlib
import io
import json
import os
import subprocess
import unittest
from unittest import mock
from pathlib import Path
from test_manager import app, ROWS, ENTRY, SimService


class Adapters(unittest.TestCase):
    def exercise(self, manager):
        calls = []
        state = {"running": False, "boot": False}

        def fake(*args, **kw):
            calls.append(args)
            code, output = 0, b""
            if args[0] == "systemctl":
                action = args[1]
                if action != "daemon-reload":
                    self.assertEqual(args[-1], "gost.service")
                if action == "is-active":
                    code = 0 if state["running"] else 3
                if action == "is-enabled":
                    code = 0 if state["boot"] else 1
            elif args[0] == "rc-service":
                self.assertEqual(args[1], "gost")
                action = args[2]
                if action == "status":
                    code = 0 if state["running"] else 3
            else:
                self.assertEqual(args[0], "rc-update")
                self.assertEqual(args[-1], "default")
                action = args[1]
                if action == "show":
                    output = b"   sshd | default\n" + (b"   gost | default\n" if state["boot"] else b"")
            if action in ("start", "stop", "restart"):
                state["running"] = action != "stop"
            if action in ("enable", "disable", "add", "del"):
                state["boot"] = action in ("enable", "add")
            self.assertIn(code, kw.get("allowed", (0,)))
            return subprocess.CompletedProcess(args, code, stdout=output)

        with mock.patch.object(app, "run", side_effect=fake), \
                mock.patch.object(app.shutil, "which", return_value=True), \
                mock.patch.object(Path, "is_dir", autospec=True,
                                  side_effect=lambda p: p.as_posix() == (
                                      "/run/systemd/system" if manager == "systemd" else "/run/openrc")), \
                mock.patch.object(app, "handshake", return_value=True):
            service = app.Service()
            self.assertEqual(manager, service.name)
            service.reload()
            service.boot(True)
            service.control("start")
            service.verify(ROWS)
            service.control("restart")
            service.control("stop")
            service.boot(False)
            self.assertFalse(service.active() or service.enabled())
        self.assertEqual(manager == "systemd", ("systemctl", "daemon-reload") in calls)

    def test_systemd(self):
        self.exercise("systemd")

    def test_openrc(self):
        self.exercise("OpenRC")

    def test_missing_init(self):
        with mock.patch.object(Path, "is_dir", return_value=False), self.assertRaises(app.Error):
            app.Service()

    def test_screen(self):
        service = SimService(None)
        service.running = service.auto = True
        with mock.patch.object(app, "load", return_value=("managed", ROWS)), \
                mock.patch.object(app, "ask", side_effect=["3", "use", "0"]), \
                contextlib.redirect_stdout(io.StringIO()) as screen:
            app.menu(service)
        self.assertIn("127.0.0.1:22026", screen.getvalue())
        self.assertNotIn(ENTRY[-1], screen.getvalue())

    def test_child_process_secrets(self):
        with mock.patch.dict(os.environ, {"SOCKS_PASS": "s", "GOST_API": "invalid"}), \
                mock.patch.object(app.subprocess, "run",
                                  return_value=subprocess.CompletedProcess([], 0)) as call:
            app.run("systemctl", "daemon-reload")
            env = call.call_args[1]["env"]
            self.assertNotIn("SOCKS_PASS", env)
            self.assertNotIn("GOST_API", env)

    def test_disallow_unexpected_parser_result(self):
        cfg = json.dumps(app.encode(ROWS)).encode()
        with app.tempfile.TemporaryDirectory() as d, mock.patch.object(app, "ROOT", Path(d)), \
                mock.patch.object(app, "run", return_value=subprocess.CompletedProcess([], 0, b"{}")), \
                self.assertRaises(app.Error):
            app.validate_gost("fake", cfg)
