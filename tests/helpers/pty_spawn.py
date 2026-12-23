#!/usr/bin/env python3
"""Run a command on a PTY and exit when that command exits.

Python 3.9's pty.spawn() keeps selecting after stdin and the master both hit
EOF, so `pty.spawn(...) < /dev/null` hangs even after the command has printed
its result. These Touch ID tests need a real /dev/tty, then a clean exit.
"""
import os
import pty
import select
import signal
import sys


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("usage: pty_spawn.py command [args...]\n")
        return 2

    pid, master = pty.fork()
    if pid == 0:
        os.execvp(sys.argv[1], sys.argv[1:])

    output = bytearray()
    status = None
    while True:
        try:
            readable, _, _ = select.select([master], [], [], 0.2)
        except InterruptedError:
            continue
        if readable:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                chunk = b""
            if chunk:
                output.extend(chunk)
                os.write(sys.stdout.fileno(), chunk)
            else:
                break
        waited, child_status = os.waitpid(pid, os.WNOHANG)
        if waited == pid:
            status = child_status
            break

    if status is None:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        _, status = os.waitpid(pid, 0)

    # Drain anything the child wrote just before exiting.
    while True:
        readable, _, _ = select.select([master], [], [], 0)
        if not readable:
            break
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        os.write(sys.stdout.fileno(), chunk)

    os.close(master)
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return 1


if __name__ == "__main__":
    sys.exit(main())
