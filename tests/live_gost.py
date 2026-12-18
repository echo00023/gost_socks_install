"""Optional integration check with a verified GOST executable. Loopback only."""
import argparse
import json
import os
import socket
import subprocess
import tempfile
import time
from pathlib import Path
from test_manager import app


def login(addr, user, password):
    username, key = user.encode(), password.encode()
    with socket.create_connection(addr, timeout=2) as sock, sock.makefile("rb") as data:
        sock.sendall(b"\x05\x01\x02")
        assert data.read(2) == b"\x05\x02", "expected RFC 1929"
        sock.sendall(bytes((1, len(username))) + username + bytes([len(key)]) + key)
        return data.read(2) == b"\x01\x00"


def exercise(binary):
    host = "127.0.0.1"
    with socket.socket() as a, socket.socket() as b:
        a.bind((host, 0))
        b.bind((host, 0))
        p, q = a.getsockname()[1], b.getsockname()[1]
    with tempfile.TemporaryDirectory() as tmp:
        app.ROOT = Path(tmp)
        cfg = app.ROOT / "check.json"
        rows = {(p, "first"): (host, "A:@#%＆?!\\'\""), (p, "second"): (host, "other secret"),
                (q, "first"): (host, "different!")}
        for stage in (1, 2):
            raw = json.dumps(app.encode(rows)).encode()
            assert app.decode(raw) == rows
            app.validate_gost(binary, raw)
            app.atomic(cfg, raw, 0o600)
            env = {k: v for k, v in os.environ.items() if not k.upper().startswith(("GOST_", "SOCKS_"))}
            proc = subprocess.Popen([binary, "-C", str(cfg)], cwd=tmp, env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            try:
                deadline = time.monotonic() + 10
                while not (app.handshake(host, p) and app.handshake(host, q)):
                    assert proc.poll() is None and time.monotonic() < deadline, "GOST not ready"
                    time.sleep(0.05)
                for (number, user), (_, pw) in rows.items():
                    assert login((host, number), user, pw)
                assert not login((host, p), "first", "different!")
                assert not login((host, q), "second", "other secret")
                if stage == 2:
                    assert not login((host, p), "first", "A:@#%＆?!\\'\"")
                    assert not login((host, p), "second", "other secret")
                print("stage", stage, "OK", len(rows), "accounts, two loopback ports")
            finally:
                if proc.poll() is None:
                    proc.terminate()
                try:
                    proc.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=4)
            if stage == 1:
                rows = app.change(rows, (p, "first"), (p, "first", host, "new password"))
                rows = app.change(rows, (p, "second"))
    print("real GOST parser, RFC 1929, port isolation, update and deletion passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    exercise(str(parser.parse_args().binary.resolve()))
