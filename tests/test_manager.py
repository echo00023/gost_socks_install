"""Read the exact single-file payload and run all writes inside a temp tree."""
import contextlib
import io
import json
import os
import socket
import tarfile
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock
from urllib.parse import quote

FILE = Path(__file__).resolve().parents[1] / "install_gost_socks5.sh"
source = FILE.read_bytes().replace(b"\r\n", b"\n")
payload = source.split(b"<<'GOST_SOCKS_PY'\n", 1)[1].split(b"\nGOST_SOCKS_PY", 1)[0] + b"\n"
app = types.ModuleType("manager")
app.payload = payload
exec(compile(payload, str(FILE), "exec"), app.__dict__)
ENTRY = (22026, "user", "127.0.0.1", "Üsér :@#%!'$\\")
ROWS = app.change({}, new=ENTRY)
V1_UNIT = b"""[Unit]
Description=Gost SOCKS5 Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/gost/gost.env
ExecStart=/usr/local/bin/gost -L ${GOST_LISTEN_URL}
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
"""
V1_RC = b"""#!/sbin/openrc-run

name="gost"
description="Gost SOCKS5 proxy"
command="/usr/local/bin/gost"
command_args="-L URL"
command_background="yes"
pidfile="/run/gost.pid"
output_log="/var/log/gost.log"
error_log="/var/log/gost.log"

start_pre() {
    rm -f /run/gost.pid
}

depend() {
    need net
}
"""


class Data(unittest.TestCase):
    def test_crud_and_passwords(self):
        key = ENTRY[:2]
        rows = ROWS
        rows = app.change(rows, new=(22026, "同事", "127.0.0.1", "ü & %"))
        rows = app.change(rows, new=(22027, "user", "::1", "new"))
        config = app.encode(rows)
        self.assertEqual(2, len(config["services"]))
        self.assertEqual(2, len(config["authers"][0]["auths"]))
        self.assertEqual(rows, app.decode(json.dumps(config).encode()))
        moved = app.change(rows, key, (22028, "rename", "::1", ENTRY[-1]))
        self.assertNotIn(key, moved)
        self.assertIn((22028, "rename"), moved)
        self.assertEqual({}, app.change(ROWS, key))
        self.assertEqual(ROWS, app.change(ROWS, new=ENTRY))

    def test_bad_inputs(self):
        for bad in ("", True, -1, 0, 65536, "1:2", "1e4", "１２", 10**20):
            with self.assertRaises(app.Error):
                app.port(bad)
        for item in ((22026, "user", "127.0.0.1", "diff"), (22026, "t", "::1", "a"),
                     (1, "", "::1", "x"), (1, "u", "::1", ""), (1, "u", "bad", "s"),
                     (1, "u", "::1", "密" * 86), (1, "\x1b[0m", "::1", "xyz")):
            with self.assertRaises(app.Error):
                app.change(ROWS, new=item)
        with self.assertRaises(app.Error):
            app.change(ROWS, (1, "missing"))
        self.assertEqual(65535, app.port("65535"))

    def test_damaged_config(self):
        for raw in (b"{", b"{}", b'{"a":1,"a":2}', b"\xff", b'{"services":[],"authers":[]}',
                    json.dumps(dict(app.encode(ROWS), api={"addr": ":81"})).encode()):
            with self.assertRaises(app.Error):
                app.decode(raw)

    def test_legacy(self):
        url = ("socks5://user:" + quote(ENTRY[-1], safe="") + "@:22026").encode()
        expected = {ENTRY[:2]: ("*", ENTRY[-1])}
        self.assertEqual(app.encode(expected)["services"][0]["addr"], ":22026")
        env = b"GOST_LISTEN_URL=" + url + b"\n"
        self.assertEqual(expected, app.legacy_rows(V1_UNIT, env))
        self.assertEqual(expected, app.legacy_rows(V1_RC.replace(b"URL", url), None))
        for unit, data in ((V1_UNIT + b"other", env), (V1_UNIT, env + b"X=1"),
                           (V1_UNIT, env.replace(b"socks5", b"http")),
                           (V1_RC + b"other", None)):
            with self.assertRaises(app.Error):
                app.legacy_rows(unit, data)

    def test_architectures(self):
        names = ("x86_64", "aarch64", "armv5tel", "armv6l", "armv7l", "i686",
                 "s390x", "loongarch64", "riscv64")
        self.assertEqual(set(app.HASHES), {app.arch(n) for n in names})
        self.assertTrue(all(len(v) == 64 for v in app.HASHES.values()))
        with self.assertRaises(app.Error):
            app.arch("unknown")

    def test_checksum_and_archive(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w:gz") as tar:
            info = tarfile.TarInfo("gost")
            info.size = 2
            tar.addfile(info, io.BytesIO(b"ok"))
        with mock.patch.dict(os.environ, {"GOST_VERSION": "3.2.6"}), \
                mock.patch.object(app.platform, "machine", return_value="x86_64"), \
                mock.patch.object(app, "fetch", return_value=data.getvalue()):
            with self.assertRaises(app.Error):
                app.download()
            with mock.patch.dict(app.HASHES, {"amd64": app.sha(data.getvalue())}):
                self.assertEqual(b"ok", app.download())

    def test_conflict(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            s.listen()
            with self.assertRaises(app.Error):
                app.preflight({}, {(s.getsockname()[1], "u"): ("127.0.0.1", "p")})

    def test_list_redacts(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            app.show(ROWS, "us")
        self.assertIn("user", out.getvalue())
        self.assertNotIn(ENTRY[-1], out.getvalue())

    def test_units(self):
        for unit in (app.SYSTEMD_UNIT, app.OPENRC_UNIT):
            self.assertIn(b"-C /etc/gost/socks5.json", unit)
            self.assertNotIn(b"socks5://", unit)
        self.assertIn(b"Restart=always", app.SYSTEMD_UNIT)
        self.assertIn(b"supervise-daemon", app.OPENRC_UNIT)
        self.assertIn(b"respawn_max=", app.OPENRC_UNIT)


class SimService:
    def __init__(self, path, name="systemd"):
        self.name = name
        self.path = path
        self.template = app.SYSTEMD_UNIT if name == "systemd" else app.OPENRC_UNIT
        self.running, self.auto, self.calls = False, False, []
        self.fail_once = False

    def active(self):
        return self.running

    def enabled(self):
        return self.auto

    def reload(self):
        self.calls.append("reload")

    def property(self, key):
        if key == "Result":
            return b"success"
        raise AssertionError(key)

    def boot(self, on):
        self.auto = on
        self.calls.append("enable" if on else "disable")

    def control(self, verb):
        self.calls.append(verb)
        self.running = verb != "stop"

    def verify(self, rows):
        if self.fail_once:
            self.fail_once = False
            raise app.Error("test fault")
        assert self.running and rows


class Transactions(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = d = Path(t.name)
        self.s = SimService(d / "gost.service")
        self.fetch = mock.Mock(return_value=b"fake")
        patches = [
            mock.patch.multiple(app, ROOT=d, LEGACY=d/"gost.env", CONFIG=d/"socks5.json", BIN=d/"gost",
                                MANAGER=d/"gost-socks", download=self.fetch, check_new=mock.Mock(),
                                locked=contextlib.nullcontext, preflight=mock.Mock(), validate_gost=mock.Mock()),
            mock.patch.object(app.shutil, "which", return_value="test"),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def install(self):
        app.commit(self.s, app.load(self.s), ROWS)
        self.assertEqual(("managed", ROWS), app.load(self.s))
        self.assertTrue(self.s.auto and self.s.running)
        self.assertEqual(1, self.fetch.call_count)
        if os.name == "posix":
            self.assertEqual(0o600, app.CONFIG.stat().st_mode & 0o777)

    def test_idempotent_update_conflict_last_delete(self):
        self.install()
        state = app.load(self.s)
        before = self.s.calls.copy()
        app.commit(self.s, state, ROWS)
        self.assertEqual(self.s.calls, before)
        extra = app.change(ROWS, new=(22026, "bob", "127.0.0.1", "x"))
        app.commit(self.s, state, extra)
        self.assertEqual(["restart"], [c for c in self.s.calls if c == "restart"])
        with self.assertRaises(app.Error):
            app.commit(self.s, state, {})
        self.assertEqual(extra, app.load(self.s)[1])
        app.commit(self.s, app.load(self.s), {})
        self.assertFalse(self.s.auto or self.s.running)
        self.assertEqual(b"", app.CONFIG.read_bytes())
        app.commit(self.s, app.load(self.s), ROWS)
        self.assertTrue(self.s.auto and self.s.running)
        self.assertEqual(1, self.fetch.call_count)

    def test_install_error(self):
        self.s.fail_once = True
        with self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, app.load(self.s), ROWS)
        self.assertEqual(("new", {}), app.load(self.s))
        self.assertFalse(app.BIN.exists() or app.MANAGER.exists() or self.s.running or self.s.auto)

    def test_run_failure_recovers_previous(self):
        self.install()
        self.s.auto = False
        self.s.fail_once = True
        before = app.CONFIG.read_bytes()
        new = app.change(ROWS, ENTRY[:2], (1000, "test", "127.0.0.1", "password"))
        with self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, app.load(self.s), new)
        self.assertTrue(self.s.running and not self.s.auto)
        self.assertEqual(before, app.CONFIG.read_bytes())
        self.assertEqual(before, (self.tmp / "socks-previous" / "socks5.json").read_bytes())

    def test_stopped_remains_stopped(self):
        self.install()
        app.manage(self.s, "stop")
        new = app.change(ROWS, ENTRY[:2], (1001, "test", "127.0.0.1", "password"))
        app.commit(self.s, app.load(self.s), new)
        self.assertFalse(self.s.running)
        self.assertTrue(self.s.auto)

    def test_failed_manual_start_stops_new_process(self):
        self.install()
        app.manage(self.s, "stop")
        for verb in ("start", "restart"):
            self.s.fail_once = True
            with self.assertRaisesRegex(app.Error, "已停止"):
                app.manage(self.s, verb)
            self.assertFalse(self.s.running)
            self.assertTrue(self.s.auto)

    def test_failed_old_config_restore_never_starts_new_config(self):
        self.install()
        previous = app.CONFIG.read_bytes()
        fail = app.atomic
        new = app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("new",))

        def fault(path, data, mode):
            if path == app.CONFIG and data == previous:
                raise OSError("disk full")
            fail(path, data, mode)

        self.s.fail_once = True
        self.s.calls.clear()
        with mock.patch.object(app, "atomic", side_effect=fault), self.assertRaisesRegex(app.Error, "无法恢复"):
            app.commit(self.s, app.load(self.s), new)
        self.assertFalse(self.s.running or self.s.auto)
        self.assertNotIn("start", self.s.calls)
        self.assertEqual((app.ROOT/"socks-previous"/app.CONFIG.name).read_bytes(), previous)
        self.assertTrue((app.ROOT/"socks.pending").exists())
        with self.assertRaises(app.Error):
            app.manage(self.s, "start")
        with self.assertRaises(app.Error):
            app.commit(self.s, app.load(self.s), ROWS)

    def test_first_stop_failure_keeps_management_files(self):
        control = self.s.control

        def fault(verb):
            if verb == "stop":
                raise app.Error("stop failed")
            control(verb)

        self.s.fail_once = True
        with mock.patch.object(self.s, "control", side_effect=fault), self.assertRaisesRegex(app.Error, "停服"):
            app.commit(self.s, app.load(self.s), ROWS)
        self.assertTrue(self.s.running)
        self.assertFalse(self.s.auto)
        for p in (app.MANAGER, app.CONFIG, app.BIN, self.s.path, app.ROOT/"socks.pending"):
            self.assertTrue(p.exists())

    def test_empty_marker_rotates_with_config(self):
        self.install()
        app.commit(self.s, app.load(self.s), {})
        app.commit(self.s, app.load(self.s), ROWS)
        previous = app.ROOT / "socks-previous"
        self.assertTrue((previous/"socks5.empty").exists())
        second = app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("changed",))
        app.commit(self.s, app.load(self.s), second)
        self.assertFalse((previous/"socks5.empty").exists())
        manifest = json.loads((previous/"manifest.json").read_bytes())
        self.assertIsNone(manifest["socks5.empty"])
        app.CONFIG.write_bytes((previous/"socks5.json").read_bytes())
        self.assertEqual(("managed", ROWS), app.load(self.s))

    def openrc(self):
        self.s = SimService(self.tmp / "init.d" / "gost", "OpenRC")

    def patch_rc_status(self, code):
        service = object.__new__(app.Service)
        service.name = "OpenRC"
        return (mock.patch.object(self.s, "active", service.active),
                mock.patch.object(app, "run", return_value=types.SimpleNamespace(returncode=code)))

    def test_unconfirmed_stop_preserves_failed_openrc_install(self):
        for code in (16, 32):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                self.s = SimService(root / "init.d" / "gost", "OpenRC")
                self.s.fail_once = True
                active, status = self.patch_rc_status(code)
                with mock.patch.multiple(app, ROOT=root, CONFIG=root/"socks5.json", BIN=root/"gost",
                                         MANAGER=root/"gost-socks"), active, status, \
                        self.assertRaisesRegex(app.Error, "未确认停服"):
                    app.commit(self.s, ("new", {}), ROWS)
                self.assertIn("stop", self.s.calls)
                self.assertNotIn("enable", self.s.calls)
                for p in ("gost", "gost-socks", "init.d/gost", "socks5.json", "socks.pending"):
                    self.assertTrue((root / p).is_file())

    def test_uncertain_openrc_state_prevents_delete_and_edit_before_writes(self):
        self.openrc()
        self.install()
        self.s.calls.clear()
        for code in (16, 32):
            active, status = self.patch_rc_status(code)
            with self.subTest(code=code), active, status, mock.patch.object(app, "atomic") as write:
                for rows in ({}, app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("changed",))):
                    with self.assertRaisesRegex(app.Error, "无法确认停服"):
                        app.commit(self.s, app.load(self.s), rows)
                write.assert_not_called()
                self.assertEqual([], self.s.calls)
                self.assertTrue(self.s.auto)
                self.assertEqual(("managed", ROWS), app.load(self.s))

    def test_first_boot_is_enabled_only_after_verification(self):
        def check(rows):
            self.assertTrue(self.s.running)
            self.assertFalse(self.s.auto)
            self.assertEqual(ROWS, rows)
            raise app.Error("failed handshake")

        with mock.patch.object(self.s, "verify", side_effect=check) as verify, \
                self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, ("new", {}), ROWS)
        verify.assert_called_once_with(ROWS)
        self.assertFalse(self.s.auto or self.s.running)
        self.assertNotIn("enable", self.s.calls)
        self.assertEqual(("new", {}), app.load(self.s))

    def test_first_boot_partial_failure_keeps_control(self):
        def fault(on):
            if on:
                self.s.auto = True
            raise app.Error("boot setting unknown")

        with mock.patch.object(self.s, "boot", side_effect=fault), \
                self.assertRaisesRegex(app.Error, "无法确认取消自启"):
            app.commit(self.s, ("new", {}), ROWS)
        self.assertFalse(self.s.running)
        self.assertTrue(self.s.auto)
        self.assertEqual(("managed", ROWS), app.load(self.s))
        for p in (app.BIN, app.MANAGER, self.s.path, app.CONFIG, app.ROOT / "socks.pending"):
            self.assertTrue(p.is_file())

    def test_disable_failure_still_restores_old_bytes_without_starting(self):
        self.install()
        self.s.calls.clear()
        self.s.fail_once = True
        old = app.CONFIG.read_bytes()
        new = app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("rejected",))
        with mock.patch.object(self.s, "boot", side_effect=app.Error("disable failed")), \
                self.assertRaisesRegex(app.Error, "取消自启失败.*socks.pending"):
            app.commit(self.s, app.load(self.s), new)
        self.assertEqual(old, app.CONFIG.read_bytes())
        self.assertEqual(old, (self.tmp/"socks-previous"/"socks5.json").read_bytes())
        self.assertTrue((self.tmp/"socks.pending").exists())
        self.assertEqual(["restart", "stop"], self.s.calls)
        self.assertFalse(self.s.running)
        self.assertTrue(self.s.auto)

    def test_interrupted_config_reports_journal_and_allows_containment(self):
        self.install()
        pending = self.tmp / "socks.pending"
        pending.write_bytes(b"{}")
        for mode in ("unit-only", "empty-no-marker"):
            if mode == "unit-only":
                app.CONFIG.unlink()
            else:
                app.CONFIG.write_bytes(b"")
            with self.subTest(mode=mode), mock.patch.object(app, "ask") as prompt:
                with self.assertRaisesRegex(app.Error, "/etc/gost/socks.pending"):
                    app.menu(self.s)
                prompt.assert_not_called()
                with self.assertRaisesRegex(app.Error, "socks.pending"):
                    app.commit(self.s, ("managed", ROWS), {})
                for action in ("start", "restart", "enable"):
                    with self.assertRaisesRegex(app.Error, "socks.pending"):
                        app.manage(self.s, action)
                self.s.running = self.s.auto = True
                app.manage(self.s, "stop")
                app.manage(self.s, "disable")
                self.assertFalse(self.s.running or self.s.auto)
                self.assertEqual(b"{}", pending.read_bytes())
        self.s.path.write_bytes(b"other unit")
        self.s.calls.clear()
        for action in ("stop", "disable"):
            with self.assertRaisesRegex(app.Error, "无法确认托管服务"):
                app.manage(self.s, action)
        self.assertEqual([], self.s.calls)

    def test_openrc_manifest_distinguishes_binary_and_service(self):
        self.openrc()
        self.install()
        previous = self.tmp / "socks-previous"
        manifest = json.loads((previous / "manifest.json").read_bytes())
        self.assertEqual({"gost.binary", "gost", "gost-socks", "socks5.json", "socks5.empty"}, set(manifest))
        self.assertTrue(all(item is None for item in manifest.values()))
        saved, folder = app.backup([app.BIN, self.s.path], False)
        for key, path in (("gost.binary", app.BIN), ("gost", self.s.path)):
            self.assertEqual(path.read_bytes(), (folder / key).read_bytes())
            self.assertEqual(path.read_bytes(), saved[path][0])

    def test_edited_backup_is_preserved_and_reported(self):
        self.install()
        extra = self.tmp/"socks-previous"/"extra"
        extra.write_bytes(b"preserve")
        with contextlib.redirect_stdout(io.StringIO()) as screen:
            app.commit(self.s, app.load(self.s), {})
        previous, = self.tmp.glob(".snapshot-*.previous")
        self.assertIn(str(previous), screen.getvalue())
        self.assertEqual(b"preserve", (previous/"extra").read_bytes())

    def test_start_limit_only_reset_after_restore(self):
        self.install()
        previous = app.CONFIG.read_bytes()
        new = app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("updated",))
        self.s.fail_once = True

        def reset(*args):
            self.assertEqual(args, ("systemctl", "reset-failed", "gost.service"))
            self.assertEqual(previous, app.CONFIG.read_bytes())
            self.assertFalse(self.s.running)

        with mock.patch.object(self.s, "property", return_value=b"start-limit-hit"), \
                mock.patch.object(app, "run", side_effect=reset) as call, \
                self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, app.load(self.s), new)
        self.assertEqual(1, call.call_count)
        self.assertTrue(self.s.running and self.s.auto)

    def test_first_write_failure_before_reload_never_stops(self):
        real = app.atomic

        def fault(path, data, mode):
            if path == app.CONFIG and data:
                raise OSError("disk error")
            real(path, data, mode)

        with mock.patch.object(app, "atomic", side_effect=fault), self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, app.load(self.s), ROWS)
        self.assertNotIn("stop", self.s.calls)
        self.assertEqual(("new", {}), app.load(self.s))

    def test_pre_write_error_preserves_working_process(self):
        self.install()
        real = app.atomic
        self.s.calls.clear()

        def fault(path, data, mode):
            if path == app.CONFIG:
                raise OSError("read-only filesystem")
            real(path, data, mode)

        new = app.change(ROWS, ENTRY[:2], ENTRY[:3] + ("updated",))
        with mock.patch.object(app, "atomic", side_effect=fault), self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, app.load(self.s), new)
        self.assertEqual([], self.s.calls)
        self.assertEqual(("managed", ROWS), app.load(self.s))

    def test_incomplete_snapshot_cannot_replace_good_backup(self):
        self.install()
        app.commit(self.s, app.load(self.s), {})
        last = app.ROOT/"socks-previous"/"socks5.json"
        before = last.read_bytes()
        original = app.atomic

        def fault(path, data, mode):
            if path.name == "manifest.json":
                raise OSError("disk full")
            original(path, data, mode)

        with mock.patch.object(app, "atomic", side_effect=fault), self.assertRaises(OSError):
            app.commit(self.s, app.load(self.s), ROWS)
        self.assertEqual(before, last.read_bytes())
        self.assertEqual(("managed", {}), app.load(self.s))

    def test_menu_no_implicit_install(self):
        with mock.patch.object(app, "ask", side_effect=["2", "6", "7", "9", "0"]), \
                contextlib.redirect_stdout(io.StringIO()) as screen:
            app.menu(self.s)
        self.fetch.assert_not_called()
        for msg in ("先选择 1 安装", "没有可检查", "服务菜单"):
            self.assertIn(msg, screen.getvalue())

    def test_empty_config_is_not_deletion(self):
        self.install()
        app.CONFIG.write_bytes(b"")
        with self.assertRaises(app.Error):
            app.load(self.s)

    def test_menu_crud(self):
        responses = ["1", "22026", "127.0.0.1", "alice", "y",
                     "2", "22026", "127.0.0.1", "bob", "y", "3", "bob",
                     "4", "2", "22027", "127.0.0.1", "carol", "y",
                     "5", "1", "y", "0"]
        with mock.patch.object(app, "ask", side_effect=responses), \
                mock.patch.object(app, "password_prompt", side_effect=["one!", "two!", None]), \
                contextlib.redirect_stdout(io.StringIO()) as screen:
            app.menu(self.s)
        self.assertEqual({(22027, "carol"): ("127.0.0.1", "two!")}, app.load(self.s)[1])
        self.assertIn("bob", screen.getvalue())
        self.assertNotIn("two!", screen.getvalue())

    def test_legacy_migration(self):
        self.s.path.write_bytes(V1_UNIT)
        app.LEGACY.write_bytes(b"GOST_LISTEN_URL=socks5://alex:p%40%26@:5000\n")
        app.BIN.write_bytes(b"original")
        self.s.running = self.s.auto = True
        state = app.load(self.s)
        app.commit(self.s, state, state[1])
        self.assertEqual(("managed", {(5000, "alex"): ("*", "p@&")}), app.load(self.s))
        self.assertEqual(V1_UNIT, (app.ROOT/"socks-v1-backup"/self.s.path.name).read_bytes())
        self.assertFalse(app.LEGACY.exists())
        self.fetch.assert_not_called()

    def test_openrc_migration_failure(self):
        self.s = SimService(self.tmp / "init", "OpenRC")
        old = V1_RC.replace(b"URL", b"socks5://user:p%23@:1234")
        self.s.path.write_bytes(old)
        app.BIN.write_bytes(b"original")
        self.s.running = self.s.auto = self.s.fail_once = True
        state = app.load(self.s)
        with self.assertRaisesRegex(app.Error, "已回退"):
            app.commit(self.s, state, state[1])
        self.assertEqual(old, self.s.path.read_bytes())
        self.assertTrue(self.s.running and self.s.auto)
        self.assertFalse(app.MANAGER.exists())
        self.assertEqual(state, app.load(self.s))

    def test_cancel(self):
        self.install()
        before = app.CONFIG.read_bytes()
        with mock.patch.object(app, "ask", side_effect=["5", "1", "n", "0"]), \
                contextlib.redirect_stdout(io.StringIO()) as screen:
            app.menu(self.s)
        self.assertIn("已取消", screen.getvalue())
        self.assertNotIn(ENTRY[-1], screen.getvalue())
        self.assertEqual(before, app.CONFIG.read_bytes())

    def test_bad_external_config(self):
        self.s.path.write_bytes(b"customized")
        with self.assertRaises(app.Error):
            app.load(self.s)
        self.assertEqual(b"customized", self.s.path.read_bytes())

    def test_env_cli(self):
        self.install()
        with mock.patch.object(app.sys, "platform", "linux"), \
                mock.patch.object(app.os, "geteuid", return_value=0, create=True), \
                mock.patch.object(app, "Service", return_value=self.s), \
                mock.patch.dict(os.environ, {"SOCKS_USER": "new", "SOCKS_PASS": "z%!1",
                                             "SOCKS_PORT": "22026"}, clear=True), \
                contextlib.redirect_stdout(io.StringIO()) as screen:
            app.main([])
            self.assertIn((22026, "new"), app.load(self.s)[1])
            os.environ["SOCKS_PORT"] = "13000"
            app.main(["edit", "22026", "new"])
            app.main(["list", "13000"])
            self.assertIn("13000", screen.getvalue())
            self.assertNotIn("z%!1", screen.getvalue())
            app.main(["delete", "13000", "new", "--yes"])
            self.assertEqual(ROWS, app.load(self.s)[1])


if __name__ == "__main__":
    unittest.main()
