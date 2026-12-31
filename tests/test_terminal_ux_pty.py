#!/usr/bin/env python3
"""Interactive run.sh smoke test in an isolated PTY with a fixture backend; never ssh/sudo."""
import errno
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[1]

def exercise(stage, cols, rows):
    pid, fd = pty.fork()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))
        os.chdir(stage)
        os.environ.update(TERM='xterm-256color', COLORTERM='truecolor', COLORFGBG='15;0',
                          HOME=str(stage / 'home'), XDG_CACHE_HOME=str(stage / 'cache'),
                          SUDO_NONINTERACTIVE='1', USER_MANAGER_TUI_ENGINE='auto')
        os.execvp('bash', ['bash', 'run.sh', '--tui'])
    buf = bytearray()
    def wait_for(label, timeout=8):
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            if label.encode() in buf:
                buf.clear()
                return
            if not select.select([fd], [], [], .05)[0]:
                continue
            try:
                part = os.read(fd, 65536)
            except OSError as err:
                if err.errno == errno.EIO:
                    break
                raise
            if not part:
                break
            if b'\x1b]11;' in part: os.write(fd, b'\x1b]11;rgb:0000/0000/0000\x1b\\')
            if b'\x1b[6n' in part: os.write(fd, b'\x1b[1;1R')
            buf.extend(part)
        raise AssertionError((cols, rows, label, bytes(buf[-500:]).decode(errors='replace')))
    try:
        if cols < 46 or rows < 19:
            wait_for("终端尺寸不足")
            os.write(fd, b's')
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
            os.kill(pid, signal.SIGWINCH)
        wait_for("USER-MANAGER")
        os.write(fd, b'\x0b')
        wait_for("跳转到页面")
        os.write(fd, b'backup')
        wait_for("backup")
        os.write(fd, b'\r')
        wait_for("备份与压缩")
        os.write(fd, b'4')
        wait_for("SSH 防爆破")
        os.write(fd, b'p')
        wait_for("确认修改当前主机 SSH 策略")
        os.write(fd, b'\x1b')
        wait_for("SSH 防爆破")
        os.write(fd, b'Q')
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            who, status = os.waitpid(pid, os.WNOHANG)
            if who:
                assert os.waitstatus_to_exitcode(status) == 0
                pid = None
                break
            time.sleep(.05)
        assert pid is None, "TUI failed to exit"
        print(f'PASS entrypoint PTY {cols}x{rows}: keyboard navigation, safe cancel, exit')
    finally:
        os.close(fd)
        if pid:
            try: os.kill(pid, signal.SIGKILL)
            except ProcessLookupError: pass
            try: os.waitpid(pid, 0)
            except ChildProcessError: pass

with tempfile.TemporaryDirectory(prefix="user-manager-test-pty-") as folder:
    stage=Path(folder)
    for x in ['run.sh','tui_manager.sh']: shutil.copy2(ROOT/x,stage/x)
    for x in ['etc','lib','templates']: shutil.copytree(ROOT/x,stage/x)
    for x in ['home','scripts','data','logs','cache','tui/bin']: (stage/x).mkdir(parents=True)
    for original in (ROOT/'scripts').glob('*.sh'):
        (stage/'scripts'/original.name).write_text('#!/bin/bash\nprintf "fixture data only\\n"\n')
    subprocess.run(['go','build','-o',str(stage/'tui/bin/um-tui'),'.'],cwd=ROOT/'tui',check=True)
    for cols,rows in [(32,12),(60,20),(80,24),(120,36)]: exercise(stage,cols,rows)
