#!/usr/bin/env python3
"""Private, bounded project audit storage. No subprocesses and no raw commands."""
import datetime as dt
import fcntl
import json
import os
import pathlib
import pwd
import re
import socket
import stat
import sys
import time
import uuid

NAME = "high_risk_audit.log"
MAX_BYTES = 5 * 1024 * 1024
GENERATIONS = 5
MAX_AGE = 90 * 86400
RESULTS = {"STARTED", "SUCCESS", "FAILED", "DENIED", "CANCELLED", "PARTIAL"}
CONFIRMATIONS = {"explicit", "not-required", "unknown", "cancelled", "denied", "automation"}
UID = os.geteuid()
ACTION = re.compile(r"[a-z][a-z0-9_.-]{0,62}\Z")
IDENT = re.compile(r"[A-Za-z0-9_.:@-]{1,100}\Z")


def location():
    override = os.environ.get("HIGH_RISK_AUDIT_DIR")
    if override:
        return pathlib.Path(override)
    if UID == 0:
        return pathlib.Path("/var/log/user-manager/high-risk")
    return pathlib.Path(pwd.getpwuid(UID).pw_dir) / ".local/state/user-manager/audit"


def open_dir(create):
    path = location()
    if not path.is_absolute() or ".." in path.parts or path == pathlib.Path("/"):
        raise ValueError("audit directory must be a dedicated absolute path")
    flags = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for i, part in enumerate(path.parts[1:]):
            final = i == len(path.parts) - 2
            try:
                child = os.open(part, flags, dir_fd=fd)
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
            s = os.fstat(fd)
            if s.st_uid not in {0, UID} or (s.st_mode & 0o022 and not
                    (not final and s.st_uid == 0 and s.st_mode & stat.S_ISVTX)):
                raise PermissionError("unsafe directory ownership or permissions")
            if final:
                if s.st_uid != UID:
                    raise PermissionError("audit directory not owned by effective account")
                if s.st_mode & 0o077:
                    raise PermissionError("audit directory is not private")
        return fd
    except BaseException:
        os.close(fd)
        raise


def open_file(fd, name, flags, create=False):
    flags |= os.O_NOFOLLOW | os.O_NONBLOCK
    if create:
        flags |= os.O_CREAT
    f = os.open(name, flags, 0o600, dir_fd=fd)
    try:
        s = os.fstat(f)
        if not stat.S_ISREG(s.st_mode) or s.st_uid != UID or s.st_nlink != 1:
            raise PermissionError("unsafe audit file")
        if s.st_mode & 0o077:
            raise PermissionError("audit file is not private")
        return f
    except BaseException:
        os.close(f)
        raise


def lock(fd):
    f = open_file(fd, NAME + ".lock", os.O_RDWR, True)
    try:
        deadline = time.monotonic() + 3
        while True:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return f
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError("audit lock unavailable")
                time.sleep(.025)
    except BaseException:
        os.close(f)
        raise


def stat_log(fd, name):
    try:
        s = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    if (not stat.S_ISREG(s.st_mode) or s.st_uid != UID or s.st_nlink != 1
            or s.st_mode & 0o077):
        raise PermissionError("unsafe audit history")
    return s


def prune(fd):
    now = time.time()
    for i in range(1, GENERATIONS+1):
        name = f"{NAME}.{i}"
        s = stat_log(fd, name)
        if s and now - s.st_mtime > MAX_AGE:
            os.unlink(name, dir_fd=fd)


def rotate(fd, extra):
    prune(fd)
    s = stat_log(fd, NAME)
    if s is None or (s.st_size + extra <= MAX_BYTES and time.time() - s.st_mtime <= MAX_AGE):
        return
    for i in reversed(range(1, GENERATIONS)):
        old = f"{NAME}.{i}"
        if stat_log(fd, old):
            os.replace(old, f"{NAME}.{i+1}", src_dir_fd=fd, dst_dir_fd=fd)
    os.replace(NAME, NAME+".1", src_dir_fd=fd, dst_dir_fd=fd)


def make_event(action, kind, target, result, confirmation, ident):
    if not ACTION.fullmatch(action) or result not in RESULTS or confirmation not in CONFIRMATIONS:
        raise ValueError("invalid audit event")
    if kind not in {"account", "ip", "path", "unit", "host", "none"}:
        raise ValueError("invalid target kind")
    if kind == "path":
        # Non-absolute, control-containing and unusually long paths are not recorded.
        if not target.startswith("/") or len(target.encode()) > 240 or not re.fullmatch(
                r"[A-Za-z0-9_./ @+-]+", target):
            target = "[path redacted]"
    elif kind == "none":
        target = "-"
    elif not IDENT.fullmatch(target):
        target = "[invalid/redacted]"
    if not re.fullmatch(r"[a-f0-9-]{1,64}", ident):
        raise ValueError("invalid event ID")
    return {"schema": 1, "severity": "HIGH_RISK",
            "timestamp": dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds"),
            "host": socket.gethostname(), "actor": pwd.getpwuid(os.getuid()).pw_name,
            "uid": os.getuid(), "effective_uid": UID, "sudo_invoker_hint": (os.environ.get("SUDO_UID", "") if UID == 0 and os.environ.get("SUDO_UID", "").isdigit() else ""), "event_id": ident,
            "action": action, "category": action.split(".")[0], "target_kind": kind,
            "target": target, "result": result, "confirmation": confirmation,
            "scope": "user-manager"}


def write(event):
    data = (json.dumps(event, ensure_ascii=True, separators=(",", ":")) + "\n").encode()
    fd = open_dir(True)
    try:
        lf = lock(fd)
        try:
            rotate(fd, len(data))
            f = open_file(fd, NAME, os.O_WRONLY | os.O_APPEND, True)
            try:
                if os.write(f, data) != len(data):
                    raise OSError("partial audit write")
                os.fsync(f)
            finally:
                os.close(f)
        finally:
            os.close(lf)
    finally:
        os.close(fd)


def read(limit, category, result):
    print("=== 高危操作 · 当前账户可见 · 仅记录 User Manager 发起的操作 ===")
    if category != "all" and not ACTION.fullmatch(category):
        raise ValueError("invalid category")
    if result != "all" and result not in RESULTS:
        raise ValueError("invalid result filter")
    try:
        fd = open_dir(False)
    except FileNotFoundError:
        print("暂无高危操作记录")
        return
    items = []
    invalid = 0
    try:
        # Atomic records always end in a newline. Query never creates files.
        for name in [f"{NAME}.{i}" for i in reversed(range(1, GENERATIONS+1))]+[NAME]:
            if stat_log(fd, name) is None:
                continue
            try:
                f = open_file(fd, name, os.O_RDONLY)
            except FileNotFoundError:  # concurrent rotation
                continue
            with os.fdopen(f, "rb") as stream:
                for line in stream:
                    try:
                        e = json.loads(line)
                        if e["schema"] != 1 or not isinstance(e["action"], str):
                            raise ValueError("unknown schema")
                        if (category in {"all", e["category"], e["action"]} and
                                result in {"all", e["result"]}):
                            items.append(e)
                            items = items[-limit:]
                    except (TypeError, ValueError, KeyError):
                        invalid += 1
        if invalid:
            print(f"提示：跳过 {invalid} 条历史非结构化或损坏记录（原文件保留）。")
        if not items:
            print("没有匹配记录")
        for e in items:
            vals = [e.get(k, "?") for k in ("timestamp","host","actor","action","target","result","confirmation","event_id")]
            # JSON-escape on display to prevent terminal control/injected rows.
            print(" | ".join(json.dumps(v, ensure_ascii=True).strip('"') for v in vals))
    finally:
        os.close(fd)


def main(argv):
    if argv[1:] == ["id"]:
        print(uuid.uuid4().hex)
    elif argv[1:] == ["path"]:
        print(location()/NAME)
    elif len(argv) == 8 and argv[1] == "write":
        write(make_event(*argv[2:]))
    elif len(argv) == 5 and argv[1] == "query":
        read(min(500, max(1, int(argv[2]))), argv[3], argv[4])
    else:
        raise ValueError("invalid audit arguments")


if __name__ == "__main__":
    try:
        main(sys.argv)
    except (OSError, ValueError, KeyError) as exc:
        print(f"高危审计不可用：{type(exc).__name__}；未确认记录落盘", file=sys.stderr)
        sys.exit(1)
