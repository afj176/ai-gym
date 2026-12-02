"""Child processes (model servers, training, installs, probes) that die with AI Gym, like OwnedModelProcess on Windows.

Every child starts in its own process group with PR_SET_PDEATHSIG = SIGKILL, so the kernel kills it if AI Gym exits
in any way, a crash or SIGKILL included. The death signal fires when the *thread* that forked the child ends, so
children are forked from one spawner thread that lives as long as the app. On a normal exit, and on SIGTERM, SIGINT
and SIGHUP, every child's whole process group is killed too, so helpers a child started go with it.
"""
from __future__ import annotations

import atexit
import ctypes
import ctypes.util
import os
import queue
import signal
import subprocess
import threading
from typing import Any

PR_SET_PDEATHSIG = 1

_owned_children: list[subprocess.Popen] = []
_lock = threading.Lock()
_requests: "queue.Queue[tuple[Any, dict, dict, threading.Event]]" = queue.Queue()
_spawner: threading.Thread | None = None

try:
    _prctl = ctypes.CDLL(ctypes.util.find_library("c") or None, use_errno=True).prctl
except (OSError, AttributeError):  # not Linux: the process-group cleanup below still applies
    _prctl = None


def _owned(parent: int):
    """Runs in the child between fork and exec: die with the parent, and never outlive a parent that is already gone."""
    def setup() -> None:
        if _prctl is not None:
            _prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0)
        if os.getppid() != parent:
            os._exit(1)
    return setup


def _serve() -> None:
    while True:
        args, kwargs, answer, ready = _requests.get()
        try:
            answer["process"] = subprocess.Popen(args, **kwargs)
        except BaseException as error:  # noqa: BLE001 - handed back to the caller's thread
            answer["error"] = error
        ready.set()


def _start_spawner() -> None:
    global _spawner
    with _lock:
        if _spawner is None or not _spawner.is_alive():
            _spawner = threading.Thread(target=_serve, name="aigym-children", daemon=True)
            _spawner.start()


def popen(args, **kwargs) -> subprocess.Popen:
    """subprocess.Popen for a child AI Gym owns: its own process group, killed with the app."""
    kwargs["start_new_session"] = True
    kwargs["preexec_fn"] = _owned(os.getpid())
    _start_spawner()
    answer: dict = {}
    ready = threading.Event()
    _requests.put((args, kwargs, answer, ready))
    ready.wait()
    if "error" in answer:
        raise answer["error"]
    process = answer["process"]
    with _lock:
        _prune()
        _owned_children.append(process)
    return process


def run(args, timeout: float | None = None, capture_output: bool = False, check: bool = False, **kwargs) -> subprocess.CompletedProcess:
    """subprocess.run on an owned child; a timeout kills the child's whole process group."""
    if capture_output:
        kwargs["stdout"] = subprocess.PIPE
        kwargs["stderr"] = subprocess.PIPE
    process = popen(args, **kwargs)
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_group(process)
        process.communicate()
        raise
    except BaseException:
        kill_group(process)
        raise
    done = subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)
    if check:
        done.check_returncode()
    return done


def kill_group(process: subprocess.Popen, sig: int = signal.SIGKILL) -> None:
    try:
        os.killpg(process.pid, sig)
    except (ProcessLookupError, PermissionError):
        pass


def _group_alive(pid: int) -> bool:
    try:
        os.killpg(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return False


def _prune() -> None:
    """Forgets children that have exited and whose process group is empty, so a reused pid is never signalled."""
    _owned_children[:] = [p for p in _owned_children if p.poll() is None or _group_alive(p.pid)]


def kill_all() -> None:
    """Kills every owned child's process group: what is left when AI Gym closes."""
    with _lock:
        _prune()
        owned = list(_owned_children)
        _owned_children.clear()
    for process in owned:
        kill_group(process)
        try:
            process.wait(5)
        except subprocess.TimeoutExpired:
            pass


def live() -> list[subprocess.Popen]:
    with _lock:
        return [p for p in _owned_children if p.poll() is None]


atexit.register(kill_all)
