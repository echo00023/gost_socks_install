#!/bin/sh
# GOST SOCKS5 manager · a single POSIX installer with a Python standard-library core.
set -eu
umask 077
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
if ! command -v python3 >/dev/null 2>&1; then
    case "${1:-menu}" in
        menu|install|migrate) ;;
        *) echo '需要 Python 3.6+。请先安装 python3。' >&2; exit 1 ;;
    esac
    if [ "$(id -u)" != 0 ] || [ "$(uname -s)" != Linux ]; then
        echo '安装 Python 需要 Linux 和 root 权限。' >&2; exit 1
    fi
    if [ "${1:-menu}" = menu ] && [ -z "${SOCKS_PASS:-}${SOCKS_PASS_FILE:-}" ]; then
        printf '管理菜单依赖 Python 3，安装 python3 和 CA 证书？[y/N] ' >&2
        IFS= read -r answer </dev/tty || exit 1
        case "$answer" in y|Y) ;; *) exit 0 ;; esac
    fi
    (
        unset SOCKS_PASS
        if command -v apk >/dev/null; then apk add --no-cache python3 ca-certificates
        elif command -v apt-get >/dev/null; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update && apt-get install -y --no-install-recommends python3 ca-certificates
        elif command -v dnf >/dev/null; then dnf install -y python3 ca-certificates
        elif command -v yum >/dev/null; then yum install -y python3 ca-certificates
        elif command -v pacman >/dev/null; then pacman -S --needed --noconfirm python ca-certificates
        elif command -v zypper >/dev/null; then zypper --non-interactive install python3 ca-certificates
        else echo '请先安装 Python 3.6+ 和 CA 证书。' >&2; exit 1
        fi
    )
fi
# Keep piped shell input separate from the controlling terminal.
exec python3 -I -c 'import sys; payload=sys.stdin.buffer.read(); exec(compile(payload, "gost-socks", "exec"))' "$@" <<'GOST_SOCKS_PY'
import argparse
import contextlib
import getpass
import hashlib
import io
import ipaddress
import json
import os
import platform
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
import urllib.request
import warnings
from pathlib import Path

if sys.version_info < (3, 6):
    sys.exit("Python 3.6+ required.")

VERSION = "2.0.0"
DEFAULT_GOST = "3.2.6"
ROOT = Path("/etc/gost")
CONFIG = ROOT / "socks5.json"
LEGACY = ROOT / "gost.env"
BIN = Path("/usr/local/bin/gost")
MANAGER = Path("/usr/local/sbin/gost-socks")
SYSTEMD = Path("/etc/systemd/system/gost.service")
OPENRC = Path("/etc/init.d/gost")
LOCK = Path("/run/gost-socks.lock")
DEFAULT_BIND = "127.0.0.1"

# SHA256 from go-gost/gost v3.2.6 checksums.txt, matched by exact filename.
HASHES = {
    "386": "864245010eff01d509b70ddd4d13cfcd44bdb683bd09f64bb294dcf4f02724df",
    "amd64": "b39037b0380ea001fb3c0c28441c2e10bfc694f90682739a65b53e55dce5238b",
    "arm64": "f674c8f4a033dc1dfd4f0d5e9602fbe5b0d0f81307bf3794f44b5b5d6d622eae",
    "armv5": "56cad2259ed61cef34f6b50c90dfea5bf4406d0c183575452d648d8e92c2c7ae",
    "armv6": "45dd156ea91f9c80086f3ed0d177d479cef23bff188640ac5232aaa005b14cc5",
    "armv7": "d0a2c0c3c8ac9ef0a7f8fc0fb1f75d1b5dec98c17d5d8680380d270f6358176e",
    "riscv64": "8ae9a77b662ff2d71a30b7a4a75096f66055bee28d151bbffb306be72d333971",
    "s390x": "dd577347b2f0b7323acc2673529314fd78563267490065c3d7f05ce5197e6191",
    "loong64": "3d90df50386afa04839d0613fcd26d18d2a2025960d5ec95e6f22be960d701c0",
}


class Error(Exception):
    pass


class Transition(Error):
    """A service changing state is neither confirmed running nor stopped."""


def require(ok, message):
    if not ok:
        raise Error(message)


def arch(machine):
    name = machine.lower()
    aliases = {"x86_64": "amd64", "aarch64": "arm64", "armv5tel": "armv5",
               "armv5l": "armv5", "armv6l": "armv6", "armv7l": "armv7",
               "armv8l": "armv7", "loongarch64": "loong64"}
    name = "386" if re.fullmatch(r"i[3-6]86", name) else aliases.get(name, name)
    require(name in HASHES, "此架构没有已核验的 GOST 发行包。")
    return name


def port(value):
    s = str(value)
    require(re.fullmatch("[0-9]{1,5}", s) and 1 <= int(s) <= 65535, "端口应为 1 到 65535。")
    return int(s)


def address(value):
    if value == "*":
        return value  # Preserve v1's unspecified listener, not just IPv4.
    try:
        require(isinstance(value, str) and "%" not in value, "请输入本机 IP 地址。")
        return str(ipaddress.ip_address(value))
    except ValueError:
        raise Error("请输入本机 IPv4 或 IPv6 地址。") from None


def credential(value, label):
    require(isinstance(value, str) and value and value.isprintable()
            and len(value.encode("utf-8")) <= 255, label + "应为 1 到 255 字节的可打印字符。")
    return value


def endpoint(host, number):
    return ("[{}]:{}" if ":" in host else "{}:{}").format(host, number)


# A flat map keyed by (port, username) is projected onto one GOST service per
# port. Membership, address and password changes therefore commit together.
def change(rows, old=None, new=None):
    result = rows.copy()
    if old is not None:
        require(old in result, "没有找到该端口和账号。")
        del result[old]
    if new is not None:
        number, user, host, password = new
        number = port(number)
        key = number, credential(user, "账号")
        pair = address(host), credential(password, "密码")
        if key in result:
            require(old is None and result[key] == pair, "账号已存在，请使用修改功能。")
        require(all(p != number or ip == pair[0] for (p, _), (ip, _) in result.items()),
                "同一端口只能使用一个监听地址。请保留该地址或另选端口。")
        result[key] = pair
    return result


def encode(rows):
    groups = {}
    for (p, user), (ip, password) in sorted(rows.items()):
        groups.setdefault(p, (ip, []))[1].append({"username": user, "password": password})
    cfg = {"services": [], "authers": [], "log": {"level": "warn"}}
    for p, (ip, users) in groups.items():
        name = "users-" + str(p)
        cfg["services"].append({"name": "socks-" + str(p), "addr": endpoint("" if ip == "*" else ip, p),
                                "handler": {"type": "socks5", "auther": name},
                                "listener": {"type": "tcp"}})
        cfg["authers"].append({"name": name, "auths": users})
    return cfg


def unique_pairs(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "配置有重复字段，已停止。")
    return obj


def decode(raw):
    # Refuse edited, unknown or incomplete files. Never drop unrelated services.
    try:
        data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_pairs)
        rows = {}
        for service, group in zip(data["services"], data["authers"]):
            host, n = service["addr"].rsplit(":", 1)
            p, ip = port(n), address(host.strip("[]") if host else "*")
            for item in group["auths"]:
                key = (p, credential(item["username"], "账号"))
                require(key not in rows, "检测到重复账号。")
                rows[key] = (ip, credential(item["password"], "密码"))
        if rows and data == encode(rows):
            return rows
    except (TypeError, KeyError, AttributeError, ValueError, RecursionError, Error):
        pass
    raise Error("配置损坏或含有非托管内容，已保留原文件。")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read_file(path, limit=8 * 1024 * 1024):
    require(not path.is_symlink(), "拒绝读写符号链接 " + str(path))
    if not path.exists():
        return None
    info = path.stat()
    require(stat.S_ISREG(info.st_mode) and info.st_size <= limit, "文件异常 " + str(path))
    return path.read_bytes()


def trusted(path):
    require(not path.is_symlink(), "拒绝操作符号链接 " + str(path))
    if path.exists() and os.name == "posix" and os.geteuid() == 0:
        info = path.stat()
        require(info.st_uid == 0 and not info.st_mode & 0o022,
                "路径必须属于 root 且其他人不可写 " + str(path))


def legacy_rows(unit, env):
    # Verify the complete 1.0.1 template before considering the encoded URL.
    text = unit.decode("utf-8").rstrip("\n")
    if env is not None:
        require(sha(text.encode()) == "7a67f6132df0e452bdedff3cf12125b26f6702398e3e7e29e5a36d5fd752158a",
                "已有其他 systemd 服务，不能自动迁移。")
        line = env.decode("utf-8").rstrip("\n")
        require(line.startswith("GOST_LISTEN_URL="), "未识别旧版环境文件。")
        url = line.split("=", 1)[1]
    else:
        match = re.search(r'^command_args="-L ([^"\n]+)"$', text, re.M)
        require(match and sha(text.replace(match[1], "${LISTEN_URL}").encode())
                == "c2f9aea39416a00044148b1069e2185306f7a6454590164a9be0aba8db349394",
                "已有其他 OpenRC 服务，不能自动迁移。")
        url = match[1]
    m = re.fullmatch(r"socks5://([\w.%~-]+):([\w.%~-]+)@:([0-9]+)", url, re.ASCII)
    require(m and not re.search("%(?![0-9A-Fa-f]{2})", url), "旧配置格式异常，未执行迁移。")
    user, password = (urllib.parse.unquote(s, errors="strict") for s in m.group(1, 2))
    return change({}, new=(m[3], user, "*", password))


SYSTEMD_UNIT = b"""[Unit]
Description=GOST SOCKS5 (gost-socks)
After=network-online.target
Wants=network-online.target
ConditionFileNotEmpty=/etc/gost/socks5.json
StartLimitIntervalSec=60
StartLimitBurst=6

[Service]
Type=simple
ExecStart=/usr/local/bin/gost -C /etc/gost/socks5.json
Restart=always
RestartSec=5s
TimeoutStopSec=20s
LimitNOFILE=65536
UMask=0077
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
PrivateTmp=true
ProtectHome=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
"""

OPENRC_UNIT = b"""#!/sbin/openrc-run
description="GOST SOCKS5 (gost-socks)"
command="/usr/local/bin/gost"
command_args="-C /etc/gost/socks5.json"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=6
respawn_period=60
rc_ulimit="-n 65536"
start_pre() {
    [ -s /etc/gost/socks5.json ] || return 1
}
depend() {
    need net
    after firewall
}
"""


def run(*args, allowed=(0,), timeout=40):
    # In particular do not forward SOCKS_PASS or GOST_* overrides to services.
    try:
        proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              stdin=subprocess.DEVNULL, timeout=timeout, env={
                                  "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                                  "LANG": "C", "SYSTEMD_PAGER": ""})
    except (OSError, subprocess.TimeoutExpired):
        raise Error("无法执行或等待超时 " + str(args[0])) from None
    require(proc.returncode in allowed, "{} 失败，退出码 {}。".format(args[0], proc.returncode))
    return proc


class Service:
    def __init__(self):
        if Path("/run/systemd/system").is_dir() and shutil.which("systemctl"):
            self.name, self.path, self.template = "systemd", SYSTEMD, SYSTEMD_UNIT
        elif Path("/run/openrc").is_dir() and shutil.which("rc-service") and shutil.which("rc-update"):
            self.name, self.path, self.template = "OpenRC", OPENRC, OPENRC_UNIT
        else:
            raise Error("没有运行中的 systemd 或 OpenRC，不能在此环境管理常驻服务。")

    def property(self, key):
        # is-enabled and is-active can return the same exit code for different
        # states and failures. Require a loaded unit and a named value.
        out = run("systemctl", "show", "-p", "LoadState", "-p", key, "gost.service").stdout
        fields = dict(line.split(b"=", 1) for line in out.splitlines() if b"=" in line)
        value = fields.get(key.encode())
        require(fields.get(b"LoadState") == b"loaded" and value, "无法确认 gost.service 已加载及其状态。")
        return value

    def active(self):
        if self.name == "systemd":
            state = self.property("ActiveState")
            if state in (b"activating", b"deactivating", b"reloading", b"refreshing"):
                raise Transition("服务正在切换状态，请稍后再试。")
            require(state in (b"active", b"inactive", b"failed"), "无法确认服务运行状态。")
            return state == b"active"
        code = run("rc-service", "gost", "status", allowed=(0, 3, 4, 8, 16, 32, 64)).returncode
        if code in (4, 8):
            raise Transition("OpenRC 正在启停服务，请稍后再试。")
        # Only "stopped" (3) is evidence that files can safely be removed.
        if code not in (0, 3):
            reason = {16: "未激活", 32: "进程崩溃", 64: "未能监管进程"}.get(code, "状态异常")
            raise Error("OpenRC {}，无法确认停服。请先停止服务并核实状态。".format(reason))
        return code == 0

    def enabled(self):
        if self.name == "systemd":
            state = self.property("UnitFileState")
            require(state in (b"enabled", b"disabled"), "无法确认服务的开机设置，已停止操作。")
            return state == b"enabled"
        return any(line.split(b"|")[0].strip() == b"gost"
                   for line in run("rc-update", "show", "default").stdout.splitlines())

    def boot(self, enable):
        if self.enabled() != enable:
            if self.name == "systemd":
                run("systemctl", "enable" if enable else "disable", "gost.service")
            else:
                run("rc-update", "add" if enable else "del", "gost", "default")
        require(self.enabled() == enable, "开机启动设置回读不一致。")

    def reload(self):
        if self.name == "systemd":
            run("systemctl", "daemon-reload")

    def control(self, verb):
        if self.name == "systemd":
            run("systemctl", verb, "gost.service", timeout=60)
        else:
            run("rc-service", "gost", verb, timeout=60)

    def verify(self, rows):
        deadline = time.monotonic() + 10
        targets = listeners(rows)
        while targets and time.monotonic() < deadline:
            try:
                # A port that was healthy in a previous round might now be down.
                if (self.active() and all(time.monotonic() < deadline and handshake(ip, p)
                                          for p, ip in targets.items()) and self.active()):
                    return
            except Transition:
                pass
            time.sleep(0.2)
        raise Error("服务启动或 SOCKS5 认证协商检查失败。")


def listeners(rows):
    return {p: ip for (p, _), (ip, _) in rows.items()}


def handshake(ip, number):
    # Ask for RFC 1929. Never send credentials to an unidentified listening process.
    host = {"*": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(ip, ip)
    try:
        with socket.create_connection((host, number), timeout=0.45) as sock:
            sock.sendall(b"\x05\x01\x02")
            with sock.makefile("rb") as reply:
                return reply.read(2) == b"\x05\x02"
    except OSError:
        return False


def preflight(previous, rows):
    known = listeners(previous)
    for p, ip in listeners(rows).items():
        if p in known:
            continue  # A managed listener keeps its port until we switch.
        try:
            with socket.socket(socket.AF_INET6 if ":" in ip else socket.AF_INET) as s:
                s.bind(("" if ip == "*" else ip, p))
        except OSError:
            raise Error("{} 无法绑定，请检查地址和端口占用。".format(endpoint(ip, p))) from None


def fetch(url, limit):
    try:
        with urllib.request.urlopen(url, timeout=30) as stream:
            require(stream.geturl().startswith("https://"), "下载地址必须使用 HTTPS。")
            data = stream.read(limit + 1)
            require(0 < len(data) <= limit, "下载大小异常。")
            return data
    except OSError:
        raise Error("无法下载 GOST，请检查版本、网络与 CA 证书。") from None


def download():
    version = os.getenv("GOST_VERSION", DEFAULT_GOST).lstrip("v")
    require(re.fullmatch(r"3\.\d{1,3}\.\d{1,3}", version, re.ASCII), "请输入 GOST 3.x.y 正式版本。")
    target = arch(platform.machine())
    filename = "gost_{}_linux_{}.tar.gz".format(version, target)
    base = "https://github.com/go-gost/gost/releases/download/v" + version + "/"
    digest = HASHES[target] if version == DEFAULT_GOST else os.getenv("GOST_SHA256")
    if not digest:
        manifest = fetch(base + "checksums.txt", 512 * 1024).decode("ascii")
        matches = [s[0] for s in (line.split() for line in manifest.splitlines())
                   if len(s) == 2 and s[1] == filename]
        require(len(matches) == 1, "官方校验清单未精确匹配发行包。")
        digest = matches[0]
    print("正在下载并校验", filename)
    archive = fetch(base + filename, 96 * 1024 * 1024)
    require(sha(archive) == digest.lower(), "SHA256 不匹配，未安装。")
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as tar:
        members = [m for m in tar if m.name in ("gost", "./gost")]
        require(len(members) == 1 and members[0].isfile() and 0 < members[0].size < 192 * 1024 * 1024,
                "发行包缺少唯一的常规 gost 文件。")
        return tar.extractfile(members[0]).read()


def atomic(path, data, mode):
    if data is None:
        if path.exists():
            path.unlink()
        return
    fd, name = tempfile.mkstemp(dir=str(path.parent), prefix=".gost-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(name, mode)
        os.replace(name, str(path))
    finally:
        if os.path.exists(name):
            os.unlink(name)


@contextlib.contextmanager
def locked():
    import fcntl
    with os.fdopen(os.open(str(LOCK), os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600), "wb") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Error("已有管理操作在执行，请稍后再试。") from None
        yield


def load(service):
    try:
        return load_config(service)
    except (Error, OSError, ValueError):
        # A crash may leave an incomplete unit/config/marker set. Make the
        # recovery record discoverable even when the dashboard cannot render.
        if (ROOT / "socks.pending").exists():
            raise Error("上次操作未完成，请检查 /etc/gost/socks.pending，按备份恢复后再试。") from None
        raise


def load_config(service):
    for path in (ROOT, service.path, CONFIG, LEGACY):
        trusted(path)
    unit, raw, env = read_file(service.path), read_file(CONFIG), read_file(LEGACY)
    empty = read_file(ROOT / "socks5.empty")
    if unit == service.template and env is None:
        require(raw is not None, "托管配置丢失，请从备份恢复。")
        require(empty == (None if raw else b"no-accounts\n"), "配置意外清空或状态异常，请检查备份。")
        return "managed", decode(raw) if raw else {}
    require(empty is None, "发现不完整的托管配置，请检查备份。")
    if unit is None and raw is None and env is None:
        return "new", {}
    require(unit and raw is None and (env is not None) == (service.name == "systemd"),
            "存在未识别的服务或配置，已停止。")
    return "legacy", legacy_rows(unit, env)


def manager_source():
    if "payload" in globals():
        return b"#!" + os.fsencode(sys.executable) + b" -I\n" + payload
    return Path(__file__).read_bytes()


def validate_gost(exe, cfg):
    # GOST -O serializes the parsed config (including secrets). Never print it.
    with tempfile.TemporaryDirectory(dir=str(ROOT)) as tmp:
        candidate = Path(tmp) / "check.json"
        atomic(candidate, cfg, 0o600)
        parsed = json.loads(run(str(exe), "-C", str(candidate), "-O", "json", timeout=15).stdout)
        expected = json.loads(cfg)
        require(isinstance(parsed, dict), "无法读取 GOST 解析结果。")
        for key in ("authers", "services"):
            require(parsed.get(key) == expected[key], "GOST 配置解析结果不一致，未切换。")


def backup(changes, migration):
    folder = ROOT / ("socks-v1-backup" if migration else "socks-previous")
    trusted(folder)
    # Build the entire snapshot before retiring its predecessor. Never mix
    # config and empty markers from different transactions.
    stage = Path(tempfile.mkdtemp(dir=str(ROOT), prefix=".snapshot-"))
    saved = {}
    manifest = {}
    prior = stage.with_name(stage.name + ".previous")
    try:
        for path in changes:
            data = read_file(path, 192 * 1024 * 1024)
            mode = stat.S_IMODE(path.stat().st_mode) if data is not None else 0
            saved[path] = (data, mode)
            # The binary and the OpenRC init script are both named "gost".
            name = "gost.binary" if path == BIN else path.name
            require(name not in manifest, "备份文件名冲突，未写入变更。")
            manifest[name] = None
            if data is not None:
                atomic(stage / name, data, 0o600)
                require((stage / name).read_bytes() == data, "备份回读失败。")
                manifest[name] = {"sha256": sha(data), "mode": oct(mode)}
        raw = json.dumps(manifest, sort_keys=True).encode()
        atomic(stage / "manifest.json", raw, 0o600)
        require((stage / "manifest.json").read_bytes() == raw, "备份清单回读失败。")
        if folder.exists():
            require(folder.is_dir(), "备份路径异常。")
            if migration:
                folder = ROOT / ("socks-v1-backup-" + stage.name[10:])
            else:
                folder.rename(prior)
        try:
            stage.rename(folder)
        except BaseException:
            if prior.exists() and not folder.exists():
                prior.rename(folder)
            raise
    finally:
        if stage.exists():
            shutil.rmtree(str(stage))
    if prior.exists():
        # Leave unfamiliar or edited backups intact rather than deleting them.
        try:
            listing = json.loads(read_file(prior / "manifest.json") or b"{}")
            present = {name for name, meta in listing.items() if meta is not None}
            if (listing and {p.name for p in prior.iterdir()} == present | {"manifest.json"}
                    and all(sha(read_file(prior / n)) == listing[n]["sha256"] for n in present)):
                shutil.rmtree(str(prior))
        except (OSError, ValueError, Error, TypeError, KeyError, AttributeError, RecursionError):
            pass
        if prior.exists():
            print("保留上一份备份", prior)
    return saved, folder


def make_bin_dir(directory):
    if not directory.exists():
        make_bin_dir(directory.parent)
        directory.mkdir(mode=0o755)
        directory.chmod(0o755)  # Override the installer's private umask only for new shared dirs.


def check_new(service):
    for path in (BIN, MANAGER, OPENRC, SYSTEMD, Path("/usr/lib/systemd/system/gost.service"),
                 Path("/lib/systemd/system/gost.service"), Path("/run/systemd/system/gost.service")):
        require(not (path.is_symlink() or path.exists()), "发现已有文件，未接管 " + str(path))
    if service.name == "systemd":
        state = run("systemctl", "show", "gost.service", "-p", "LoadState", allowed=(0, 4))
        require(state.stdout.strip() == b"LoadState=not-found", "检测到其他 gost 服务。")


def stop_checked(service):
    service.control("stop")
    require(not service.active(), "无法确认服务已停止。")


def start_checked(service, rows, verb="start"):
    try:
        service.control(verb)
        service.verify(rows)
    except (Exception, KeyboardInterrupt) as exc:
        try:
            stop_checked(service)
        except (Exception, KeyboardInterrupt):
            raise Error("启动检查失败且无法确认已停止，请立即核查服务。") from exc
        raise Error("启动检查失败，服务已停止。") from exc


def data_matches(path, data, mode):
    if read_file(path, 192 * 1024 * 1024) != data:
        return False
    return data is None or os.name != "posix" or stat.S_IMODE(path.stat().st_mode) == mode


def rollback(service, saved, state, active, enabled, attempted, boot_attempted, stopped):
    kind, old = state
    first = kind == "new"
    if not (attempted or boot_attempted or stopped):
        if all(data_matches(p, *original) for p, original in saved.items()):
            if not first:
                require(service.active() == active and service.enabled() == enabled, "原服务状态发生变化。")
            return
    limited = False
    if attempted and active and service.name == "systemd":
        try:
            limited = service.property("Result") == b"start-limit-hit"
        except Error:
            pass

    # Before the first load the unit has never run. Otherwise a stopped process
    # is a strict prerequisite for replacing/removing its files.
    try:
        if attempted or (active and not stopped):
            stop_checked(service)
        elif not first:
            require(not service.active(), "服务状态已变化。")
    except (Exception, KeyboardInterrupt) as exc:
        try:
            service.boot(False)
        except (Exception, KeyboardInterrupt):
            raise Error("无法确认停服或取消自启，保留全部接管文件，请立即核查。") from exc
        raise Error("未确认停服，已取消自启并保留全部接管文件。") from exc
    disable_failed = False
    if attempted or boot_attempted or (not first and enabled):
        try:
            service.boot(False)
        except (Exception, KeyboardInterrupt) as exc:
            if first:
                raise Error("已停服但无法确认取消自启，保留全部接管文件，请立即核查开机设置。") from exc
            # Even when disable fails, a stopped service must not be left
            # pointing at the rejected configuration on the next boot.
            disable_failed = True
    changed = [p for p, original in saved.items() if not data_matches(p, *original)]
    for path in changed:
        try:
            atomic(path, *saved[path])
        except (Exception, KeyboardInterrupt) as exc:
            raise Error("无法恢复 " + str(path) + "，未重新启动。") from exc
    for path, original in saved.items():
        require(data_matches(path, *original), "恢复后的内容或权限不一致 " + str(path))
    require(load_config(service) == state, "原配置未恢复，禁止重新启动。")
    if service.path in changed:
        service.reload()
    if disable_failed:
        raise Error("已停服并核实原文件，取消自启失败，未重新启动。请立即核查开机设置。")
    if not first:
        service.boot(enabled)
        if active:
            if limited:
                # Only reset the affected unit once after verifying the old state.
                run("systemctl", "reset-failed", "gost.service")
            start_checked(service, old)
        else:
            require(not service.active(), "未恢复到原停止状态。")


def require_idle():
    pending = ROOT / "socks.pending"
    require(read_file(pending) is None, "上次操作中断，请先按 socks.pending 中的备份位置核对恢复。记录在 /etc/gost/socks.pending。")
    return pending


def apply(service, state, rows):
    pending = require_idle()
    kind, old = state
    first, migrate = kind == "new", kind == "legacy"
    if kind == "managed" and rows == old:
        return "配置没有变化，未写入或重启。"
    require(not first or rows, "首次安装需要至少一个账号。")
    if service.name == "OpenRC":
        require(shutil.which("supervise-daemon"), "需要支持 supervise-daemon 的 OpenRC。")
    if first:
        check_new(service)
    if migrate:
        require(not MANAGER.exists() and not MANAGER.is_symlink(), "已有同名管理命令，未覆盖。")
    if not first:
        trusted(BIN)
        require(BIN.is_file() and not BIN.is_symlink(), "原版 GOST 文件缺失或路径异常。")
    was_active = not first and service.active()
    was_enabled = not first and service.enabled()
    preflight(old if was_active else {}, rows)
    cfg = (json.dumps(encode(rows), ensure_ascii=False, indent=2) + "\n").encode() if rows else b""
    require(len(cfg) <= 8 * 1024 * 1024 and (not rows or decode(cfg) == rows), "配置自检失败。")
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    changes = {}
    if first:
        changes[BIN] = (download(), 0o755)
    if first or migrate:
        changes[MANAGER] = (manager_source(), 0o700)
        changes[service.path] = (service.template, 0o644 if service.name == "systemd" else 0o755)
        if migrate and service.name == "systemd":
            changes[LEGACY] = (None, 0)
    changes[CONFIG] = (cfg, 0o600)
    changes[ROOT / "socks5.empty"] = (None if rows else b"no-accounts\n", 0o600)
    for path in changes:
        if not path.parent.is_dir():
            make_bin_dir(path.parent)
        trusted(path.parent)
    if rows and not first:
        validate_gost(BIN, cfg)
    saved, recovery = backup(changes, migrate)
    start = bool(rows) and (was_active or first or not old)
    auto = bool(rows) and (was_enabled or first or not old)
    attempted = boot_attempted = stopped = False
    journal = {"backup": recovery.name, "previous": kind, "active": was_active, "enabled": was_enabled}
    atomic(pending, json.dumps(journal, sort_keys=True).encode(), 0o600)
    try:
        if was_active and (migrate or not rows):
            stop_checked(service)
            stopped = True
        for path, (data, mode) in changes.items():
            atomic(path, data, mode)
            if path == BIN:
                validate_gost(BIN, cfg)
        require(load_config(service) == ("managed", rows), "落盘后回读不一致。")
        if first or migrate:
            service.reload()
        if start:
            attempted = True
            service.control("restart" if was_active and not migrate else "start")
            service.verify(rows)
        else:
            require(not service.active(), "服务未按预期停止。")
        # Never enable a fresh installation until all listeners are ready.
        boot_attempted = True
        service.boot(auto)
        pending.unlink()
    except (Exception, KeyboardInterrupt) as exc:
        try:
            rollback(service, saved, state, was_active, was_enabled, attempted, boot_attempted, stopped)
            pending.unlink()
        except (Exception, KeyboardInterrupt) as failure:
            detail = str(failure) if isinstance(failure, Error) else "请核对服务、磁盘和权限。"
            raise Error("回退未完全成功。" + detail + " 请核查自启和 /etc/gost/socks.pending。备份位置 " + str(recovery)) from None
        reason = str(exc) if isinstance(exc, Error) else "写入或校验中断。"
        raise Error(reason + " 已回退。") from None
    if not rows:
        return "最后一个账号已删除，服务与开机启动均已关闭。"
    return "已保存，服务和认证协商正常。" if start else "已保存，服务保持停止。"


def commit(service, state, rows):
    with locked():
        require(load(service) == state, "配置已被其他操作修改，请重新读取后再试。")
        return apply(service, state, rows)


def manage(service, action):
    with locked():
        if read_file(ROOT / "socks.pending") is not None:
            require(action in ("stop", "disable"), "上次操作未完成，请先检查 /etc/gost/socks.pending 并恢复。")
            # A partial config cannot be parsed. Only allow containment for
            # the exact managed unit, never a foreign or untrusted service.
            trusted(ROOT)
            trusted(service.path)
            require(read_file(service.path) == service.template, "无法确认托管服务，请检查 /etc/gost/socks.pending。")
            if action == "stop":
                stop_checked(service)
            else:
                service.boot(False)
            return "服务操作完成。"
        kind, rows = load(service)
        require(kind == "managed", "请先安装或迁移。")
        require(rows or action in ("stop", "disable"), "没有账号，请先添加。")
        if action in ("start", "restart", "enable"):
            trusted(BIN)
            require(BIN.is_file(), "原版 GOST 文件缺失。")
        if action in ("enable", "disable"):
            service.boot(action == "enable")
        elif action == "stop":
            stop_checked(service)
        else:
            was_active = service.active()
            if action == "start" and was_active:
                service.verify(rows)
                return "服务已在运行，认证协商正常。"
            if was_active:
                try:
                    service.control("restart")
                    service.verify(rows)
                except (Exception, KeyboardInterrupt) as exc:
                    stop_checked(service)
                    require(load(service) == (kind, rows), "配置已变化，服务已停止。")
                    start_checked(service, rows)
                    raise Error("重启检查失败，已重新启动并核实原配置。") from exc
            else:
                start_checked(service, rows)
    return "服务操作完成。"


def show(rows, query="", select=False):
    keys = [key for key in sorted(rows)
            if query.casefold() in ("{} {} {}".format(key[0], key[1], rows[key][0])).casefold()]
    if not keys:
        print("  暂无匹配账号。")
    for i, (p, user) in enumerate(keys, 1):
        print("  {:>2}  {}   {}".format(i, endpoint(rows[p, user][0], p), user))
    if select and keys:
        answer = ask("选择序号，回车取消")
        if answer:
            require(re.fullmatch("[0-9]{1,7}", answer) and
                    1 <= int(answer) <= len(keys), "序号无效。")
            return keys[int(answer) - 1]
    return None


def secret_env():
    value = os.environ.get("SOCKS_PASS")
    filename = os.environ.get("SOCKS_PASS_FILE")
    if filename:
        require(value is None, "请只指定一种密码输入方式。")
        path = Path(filename)
        data = read_file(path, 1024)
        require(data is not None and not (path.stat().st_mode & 0o077), "密码文件必须存在且仅所有者可读。")
        value = data.decode("utf-8").rstrip("\r\n")
    return value


def ask(label, default=""):
    suffix = " [{}]".format(default) if default else ""
    return input("  " + label + suffix + " › ").strip() or default


def password_prompt(edit):
    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        try:
            value = getpass.getpass("  新密码（回车保留）› " if edit else "  密码（隐藏输入）› ")
            if edit and not value:
                return None
            credential(value, "密码")
            require(value == getpass.getpass("  再次输入密码 › "), "两次密码不同。")
            return value
        except getpass.GetPassWarning:
            raise Error("无法隐藏密码，请使用交互终端。") from None


def updated(rows, old, interactive):
    if old:
        require(old in rows, "账号不存在。")
    p, user = old or (22026, "global")
    ip, password = rows.get(old, (DEFAULT_BIND, None))
    if interactive:
        number = port(ask("监听端口", str(p)))
        ip = address(ask("监听 IP", listeners(rows).get(number, ip)))
        user = ask("用户名", user)
        password = password_prompt(bool(old)) or password
    else:
        number = port(os.getenv("SOCKS_PORT", str(p)))
        ip = address(os.getenv("SOCKS_BIND", listeners(rows).get(number, ip)))
        user = os.getenv("SOCKS_USER", user)
        supplied = secret_env()
        if supplied is not None:
            password = supplied
    require(password is not None, "请设置 SOCKS_PASS_FILE 或 SOCKS_PASS。")
    result = change(rows, old, (number, user, ip, password))
    if ip == "*" or not ipaddress.ip_address(ip).is_loopback:
        print("  ! 此地址允许非本机连接，请用防火墙限定客户端。")
    if interactive:
        print("  保存目标  {}   {}".format(endpoint(ip, number), user))
    return result


def color(code, text):
    if sys.stdout.isatty() and "NO_COLOR" not in os.environ and os.getenv("TERM") != "dumb":
        return "\033[{}m{}\033[0m".format(code, text)
    return text


def dashboard(service, state, strict=False):
    kind, rows = state
    if kind == "new":
        status = color("33", "尚未安装")
    else:
        try:
            status = color("32", "运行中") if service.active() else color("33", "已停止")
            status += "   开机" + ("自启" if service.enabled() else "不启动")
        except Error as exc:
            if strict:
                if (ROOT / "socks.pending").exists():
                    raise Error("上次操作未完成，请检查 /etc/gost/socks.pending。" + str(exc)) from None
                raise
            status = color("33", "状态待确认  " + str(exc))
        if kind == "legacy":
            status += "   " + color("33", "旧版待迁移")
    columns = shutil.get_terminal_size((80, 24)).columns
    title = "     账号与服务管理" if columns >= 48 else ""
    print("\n  " + color("1;36", "GOST  /  SOCKS5") + title + "   v" + VERSION)
    rule = color("90", "  " + "─" * max(1, min(44, columns - 3)))
    print(rule)
    print("  {}   {}".format(service.name, status))
    print("  {} 个监听端口   {} 个账号".format(len(listeners(rows)), len(rows)))
    if (ROOT / "socks.pending").exists():
        print(color("33", "  上次操作未完成，请检查 /etc/gost/socks.pending。"))
    print(rule)


def draw_menu():
    labels = ("安装或迁移", "新增账号", "查询列表", "修改账号",
              "删除账号", "检查监听", "服务管理", "退出")
    narrow = shutil.get_terminal_size((80, 24)).columns < 48
    for i, label in enumerate(labels):
        number = str(i + 1) if i < 7 else "0"
        style = "1;33" if i == 4 else "1;36"
        blank = " " * max(0, 12 - 2 * len(label))
        print("  " + color(style, number) + " " + label,
              end="\n" if narrow or i in (2, 5, 7) else blank)


def confirmed(label):
    return ask(label + " [y/N]").lower() in ("y", "yes")


def menu(service):
    while True:
        state = kind, rows = load(service)
        dashboard(service, state)
        draw_menu()
        choice = ask("选择")
        try:
            if choice in ("", "0"):
                return
            if choice == "3":
                show(rows, ask("按账号、IP 或端口查询，回车列出全部"))
                continue
            if choice == "6":
                require(rows, "没有可检查的账号。")
                for p, ip in sorted(listeners(rows).items()):
                    print(" ", endpoint(ip, p), "需要账号认证" if handshake(ip, p) else "未就绪")
                continue
            if choice == "7":
                print("  1 启动  2 停止  3 重启  4 开机自启  5 取消自启  0 返回")
                option = ask("选择")
                if option in ("", "0"):
                    continue
                action = {"1": "start", "2": "stop", "3": "restart",
                          "4": "enable", "5": "disable"}.get(option)
                require(action, "请选择服务菜单中的编号。")
                if confirmed("确认执行"):
                    print(manage(service, action))
                continue
            require(choice in "1245" and len(choice) == 1, "请选择菜单中的编号。")
            require_idle()
            if choice == "1" and kind == "legacy":
                show(rows)
                print("  保留原有通配监听和账号，可能包含 IPv6。建议迁移后修改旧密码。")
                candidate = rows
            elif choice in ("1", "2"):
                require(kind != "legacy", "请先选择 1 迁移旧配置。")
                require(choice != "2" or kind == "managed", "请先选择 1 安装。")
                require(choice != "1" or kind == "new", "已经安装，请选择 2 新增账号。")
                candidate = updated(rows, None, True)
            else:
                require(kind == "managed", "请先安装或迁移。")
                selected = show(rows, select=True)
                if not selected:
                    continue
                if choice == "4":
                    candidate = updated(rows, selected, True)
                else:
                    candidate = change(rows, selected)
                    print("  删除账号  {}   {}".format(*selected))
                    if not candidate:
                        print("  最后一条记录，删除后将停止服务并取消自启。")
            if confirmed("应用以上变更"):
                print(commit(service, state, candidate))
            else:
                print("  已取消，未保存。")
        except Error as exc:
            print(color("33", "  " + str(exc)))


def main(argv):
    os.umask(0o077)
    for name in ("stdout", "stderr"):
        stream = getattr(sys, name)
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8")
        elif hasattr(stream, "buffer") and stream.encoding.lower() in ("ascii", "ansi_x3.4-1968"):
            setattr(sys, name, io.TextIOWrapper(stream.detach(), encoding="utf-8", line_buffering=True))
    parser = argparse.ArgumentParser(prog="gost-socks", description="GOST SOCKS5 账号与服务管理",
                                     epilog="新增、修改使用 SOCKS_USER、SOCKS_PORT、SOCKS_BIND 及 SOCKS_PASS_FILE。")
    parser.add_argument("--version", action="version", version=VERSION)
    cmds = parser.add_subparsers(dest="cmd", metavar="命令")
    for cmd, title in (("menu", "中文管理菜单"), ("install", "首次安装或核对已有账号"),
                       ("add", "新增账号"), ("status", "查看状态"), ("check", "检查本机认证协商"),
                       ("start", "启动"), ("stop", "停止"), ("restart", "重启"),
                       ("enable", "设置开机启动"), ("disable", "取消开机启动")):
        cmds.add_parser(cmd, help=title)
    cmds.add_parser("list", help="查询账号").add_argument("query", nargs="?", default="")
    for cmd, title in (("edit", "修改账号"), ("delete", "删除账号"), ("migrate", "迁移 v1.0.1")):
        sub = cmds.add_parser(cmd, help=title)
        if cmd != "migrate":
            sub.add_argument("port", metavar="端口")
            sub.add_argument("user", metavar="账号")
        if cmd != "edit":
            sub.add_argument("--yes", required=True, action="store_true", help="确认执行")
    args = parser.parse_args(argv)
    cmd = args.cmd
    if not cmd:
        cmd = "install" if any(k in os.environ for k in
                               ("SOCKS_USER", "SOCKS_PASS", "SOCKS_PORT", "SOCKS_PASS_FILE")) else "menu"
    require(sys.platform.startswith("linux") and os.geteuid() == 0, "需要 Linux 和 root 权限。")
    service = Service()
    if cmd == "menu":
        try:
            sys.stdin = open("/dev/tty", encoding="utf-8")
        except OSError:
            raise Error("请使用交互终端，或用 --help 查看非交互命令。") from None
        menu(service)
        return
    if cmd in ("start", "stop", "restart", "enable", "disable"):
        print(manage(service, cmd))
        return
    if cmd not in ("status", "list", "check"):
        require_idle()
    state = kind, rows = load(service)
    if cmd == "status":
        dashboard(service, state, strict=True)
        return
    if cmd == "list":
        show(rows, args.query)
        return
    if cmd == "check":
        require(rows, "没有可检查的账号。")
        service.verify(rows)
        print("服务运行中，所有端口均要求账号认证。")
        return
    if cmd == "migrate":
        require(kind == "legacy", "没有可迁移的 v1.0.1 配置。")
        candidate = rows
    else:
        require(kind != "legacy", "发现旧配置，请先执行 migrate --yes。")
        require(kind == "managed" or cmd == "install", "请先执行 install。")
        if cmd in ("edit", "delete"):
            key = (port(args.port), args.user)
            candidate = change(rows, key) if cmd == "delete" else updated(rows, key, False)
        else:
            candidate = updated(rows, None, False)
    print(commit(service, state, candidate))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (EOFError, KeyboardInterrupt):
        sys.exit("\n操作已取消。")
    except Error as error:
        sys.exit("错误  " + str(error))
    except (OSError, UnicodeError, ValueError, tarfile.TarError) as error:
        sys.exit("操作失败，请检查权限、磁盘、编码与下载内容（{}）。".format(type(error).__name__))
GOST_SOCKS_PY
