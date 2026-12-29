#!/usr/bin/env python3
"""Bounded subprocess supervisor for Simple System Monitor.

Usage: run-bounded.py MAX_BYTES DEADLINE_MS COMMAND [ARG...]

Caps stdout BEFORE it reaches Quickshell's parser (SplitParser / StdioCollector)
and supervises the child process group with a hard wall-clock deadline:
- Reads at most MAX_BYTES + 1 bytes in nonblocking chunks so memory never grows
  with an unbounded or newline-free stream.
- Masks SIGINT/SIGTERM around Popen and ownership transfer so a cancelled
  collection can never leak an orphaned child process group.
- Kills the entire child process group (start_new_session=True) on byte
  overflow, deadline expiry, or wrapper cancellation (SIGINT/SIGTERM).
- Forwards stdout ONLY when the child exits 0 and total output <= MAX_BYTES;
  on any failure, emits zero bytes on stdout so QML retains its last valid stats.
"""

import ctypes
import os
import selectors
import signal
import subprocess
import sys
import time

PR_SET_PDEATHSIG = 1
_LIBC = None
try:
    _LIBC = ctypes.CDLL("libc.so.6", use_errno=False)
except OSError:
    _LIBC = None

EXIT_ARGS = 64
EXIT_INTERNAL = 70
EXIT_OVERFLOW = 74
EXIT_TIMEOUT = 124
EXIT_CANNOT_EXEC = 126
EXIT_NOT_FOUND = 127

MAX_ALLOWED_BYTES = 1024 * 1024  # 1 MiB hard ceiling
MAX_ALLOWED_MS = 60000           # 60 s hard ceiling
READ_CHUNK = 4096
HANDLED_SIGNALS = {signal.SIGINT, signal.SIGTERM}

_child = None


def kill_group(proc):
    if proc is None:
        return
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        try:
            proc.kill()
        except OSError:
            pass


def reap_child(proc):
    global _child
    if proc is None:
        return 0
    previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, HANDLED_SIGNALS)
    try:
        try:
            code = proc.wait(timeout=1.0)
        except subprocess.TimeoutExpired:
            kill_group(proc)
            code = proc.wait()
        if _child is proc:
            _child = None
        return 128 - code if code < 0 else code
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)


def handle_signal(signum, _frame):
    global _child
    signal.pthread_sigmask(signal.SIG_BLOCK, HANDLED_SIGNALS)
    proc = _child
    _child = None
    if proc is not None and proc.poll() is None:
        kill_group(proc)
        try:
            proc.wait(timeout=1.0)
        except Exception:
            pass
    os._exit(128 + signum)


def parse_positive_int(raw, maximum):
    if not raw or not raw.isdigit() or len(raw) > 10:
        return None
    val = int(raw)
    if val < 1 or val > maximum:
        return None
    return val


def _make_child_preexec(parent_pid):
    """Start a new session for process-group cleanup AND die if the supervisor dies."""
    def _preexec():
        os.setsid()
        signal.pthread_sigmask(signal.SIG_UNBLOCK, HANDLED_SIGNALS)
        if _LIBC is not None:
            try:
                _LIBC.prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0)
            except Exception:
                pass
        if os.getppid() != parent_pid:
            os._exit(1)
    return _preexec


def main(argv):
    global _child

    if len(argv) < 4:
        return EXIT_ARGS

    max_bytes = parse_positive_int(argv[1], MAX_ALLOWED_BYTES)
    deadline_ms = parse_positive_int(argv[2], MAX_ALLOWED_MS)
    if max_bytes is None or deadline_ms is None:
        return EXIT_ARGS

    command = argv[3:]
    deadline = time.monotonic() + (deadline_ms / 1000.0)
    parent_pid = os.getpid()

    previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, HANDLED_SIGNALS)
    try:
        try:
            proc = subprocess.Popen(
                command,
                shell=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                preexec_fn=_make_child_preexec(parent_pid),
            )
        except FileNotFoundError:
            return EXIT_NOT_FOUND
        except PermissionError:
            return EXIT_CANNOT_EXEC
        except OSError:
            return EXIT_INTERNAL
        _child = proc
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)

    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)

    buf = bytearray()
    selector = selectors.DefaultSelector()
    selector.register(fd, selectors.EVENT_READ)

    try:
        remaining_bytes = max_bytes + 1
        eof = False
        while not eof:
            remaining_sec = deadline - time.monotonic()
            if remaining_sec <= 0:
                kill_group(proc)
                reap_child(proc)
                return EXIT_TIMEOUT

            events = selector.select(timeout=min(remaining_sec, 0.05))
            if not events:
                if proc.poll() is not None:
                    try:
                        while remaining_bytes > 0:
                            chunk = os.read(fd, min(remaining_bytes, READ_CHUNK))
                            if not chunk:
                                eof = True
                                break
                            buf += chunk
                            remaining_bytes -= len(chunk)
                    except BlockingIOError:
                        eof = True
                    break
                continue

            try:
                while remaining_bytes > 0:
                    chunk = os.read(fd, min(remaining_bytes, READ_CHUNK))
                    if not chunk:
                        eof = True
                        break
                    buf += chunk
                    remaining_bytes -= len(chunk)
                    if len(buf) > max_bytes:
                        kill_group(proc)
                        reap_child(proc)
                        return EXIT_OVERFLOW
            except BlockingIOError:
                pass

        if len(buf) > max_bytes:
            kill_group(proc)
            reap_child(proc)
            return EXIT_OVERFLOW

        while proc.poll() is None:
            remaining_sec = deadline - time.monotonic()
            if remaining_sec <= 0:
                kill_group(proc)
                reap_child(proc)
                return EXIT_TIMEOUT
            time.sleep(min(remaining_sec, 0.01))

        code = reap_child(proc)
        if code != 0:
            return code

        sys.stdout.buffer.write(buf)
        sys.stdout.buffer.flush()
        return 0
    finally:
        try:
            selector.close()
        except Exception:
            pass
        try:
            proc.stdout.close()
        except Exception:
            pass
        if _child is not None and _child.poll() is None:
            kill_group(_child)
            reap_child(_child)


if __name__ == "__main__":
    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)
    sys.exit(main(sys.argv))
