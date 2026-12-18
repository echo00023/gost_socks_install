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


def check_relay(sock, data):
    """Exercise CONNECT with a local listener and a short round trip."""
    with socket.socket() as target:
        target.settimeout(3)
        target.bind(("127.0.0.1", 0))
        target.listen(1)
        host, port = target.getsockname()
        sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(host) + port.to_bytes(2, "big"))
        assert data.read(3) == b"\x05\x00\x00", "CONNECT failed"
        atyp = data.read(1)
        size = {b"\x01": 4, b"\x04": 16}.get(atyp)
        if atyp == b"\x03":
            size = data.read(1)[0]
        assert size and len(data.read(size + 2)) == size + 2
        with target.accept()[0] as peer:
            peer.settimeout(3)
            sock.sendall(b"ping")
            with peer.makefile("rb") as incoming:
                assert incoming.read(4) == b"ping"
            peer.sendall(b"pong")
            assert data.read(4) == b"pong"


def login(addr, user, password, relay=False):
    username, key = user.encode(), password.encode()
    with socket.create_connection(addr, timeout=2) as sock, sock.makefile("rb") as data:
        # Even a client offering anonymous access first must authenticate.
        sock.sendall(b"\x05\x02\x00\x02")
        assert data.read(2) == b"\x05\x02", "expected RFC 1929"
        sock.sendall(bytes((1, len(username))) + username + bytes([len(key)]) + key)
        reply = data.read(2)
        assert len(reply) == 2 and reply[0] == 1, "missing RFC 1929 reply"
        if reply[1] != 0:
            return False
        if relay:
            check_relay(sock, data)
        return True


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
                (q, "first"): (host, "different!"), (q, "演示"): (host, "测试 密码/%")}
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
                    assert login((host, number), user, pw, relay=True)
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
    print("real GOST parser, RFC 1929, loopback relay, port isolation, update and deletion passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    exercise(str(parser.parse_args().binary.resolve()))
