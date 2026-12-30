"""In-process WebView2 window for the packaged TypeScript desktop application."""

from __future__ import annotations

import ctypes
import json
import os
import sys
import tempfile
import threading
import time
import webbrowser
from collections.abc import Callable
from functools import partial
from pathlib import Path
from queue import Empty, Full, Queue
from typing import Any

Handler = Callable[[str, dict[str, Any]], dict[str, Any]]
MAX_MESSAGE = 64 * 1024
_MESSAGE_CALLBACK = ctypes.CFUNCTYPE(None, ctypes.c_char_p)
ALREADY_RUNNING = 2
RUNTIME_MISSING = 4
RENDERER_FAILED = 7
SHOWN_EXISTING = 9
RENDERER_RESTART_SECONDS = 60
WEBVIEW2_DOWNLOAD_URL = "https://developer.microsoft.com/microsoft-edge/webview2/#download"


def _resource_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys._MEIPASS)
    return Path(__file__).resolve().parents[2] / "build" / "windows-assets"


class WindowBridge:
    """Keep native UI callbacks short and admit at most one user action at once."""

    def __init__(self, handler: Handler, post: Callable[[bytes], Any], ready: Callable[[], None]):
        self.handler = handler
        self.post = post
        self.ready = ready
        self.closed = threading.Event()
        self._action_in_progress = threading.Lock()
        self._state_requests: Queue = Queue(maxsize=1)
        self._actions: Queue = Queue(maxsize=1)
        self._threads = [
            threading.Thread(target=self._serve, args=(self._state_requests, False), daemon=True),
            threading.Thread(target=self._serve, args=(self._actions, True), daemon=True),
        ]
        for thread in self._threads:
            thread.start()

    def receive(self, raw: bytes | None) -> None:
        if self.closed.is_set() or not raw or len(raw) > MAX_MESSAGE:
            return
        try:
            request = json.loads(raw)
        except (ValueError, UnicodeError, RecursionError):
            return
        if not isinstance(request, dict):
            return
        request_id = request.get("id")
        if type(request_id) is not int or not 0 < request_id <= 2**53 - 1:
            return
        command, args = request.get("command"), request.get("args")
        if set(request) != {"id", "command", "args"} or not isinstance(command, str) or not isinstance(args, dict):
            self._reply(request_id, error="请求格式无效")
            return
        if command == "ready":
            rendered = all(args.get(key) is True for key in ("painted", "overview", "diagnostics"))
            self._reply(request_id, value={"accepted": rendered})
            if rendered:
                self.ready()
            return
        is_action = command != "state"
        if is_action and not self._action_in_progress.acquire(blocking=False):
            self._reply(request_id, error="已有操作正在进行")
            return
        try:
            (self._actions if is_action else self._state_requests).put_nowait((request_id, command, args))
        except Full:
            if is_action:
                self._action_in_progress.release()
            self._reply(request_id, error="已有操作正在进行")

    def _serve(self, requests: Queue, is_action: bool) -> None:
        while not self.closed.is_set():
            try:
                request_id, command, args = requests.get(timeout=0.2)
            except Empty:
                continue
            try:
                if not self.closed.is_set():
                    try:
                        value = self.handler(command, args)
                    except Exception:
                        # Provider errors can carry request data. Never expose exception text to JS or logs.
                        self._reply(request_id, error="操作失败，请查看诊断")
                    else:
                        self._reply(request_id, value=value)
            finally:
                args.clear()
                if is_action:
                    self._action_in_progress.release()

    def _reply(self, request_id: int, *, value: Any = None, error: str | None = None) -> None:
        if self.closed.is_set():
            return
        reply = {"id": request_id, "ok": error is None}
        reply["value" if error is None else "error"] = value if error is None else error
        try:
            encoded = json.dumps(reply, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
        except (TypeError, ValueError, RecursionError):
            encoded = json.dumps({"id": request_id, "ok": False, "error": "无效的状态响应"}).encode()
        self.post(encoded)

    def close(self) -> None:
        self.closed.set()
        for requests in (self._actions, self._state_requests):
            while True:
                try:
                    _, _, args = requests.get_nowait()
                    args.clear()
                except Empty:
                    break


def _startup_error(message: str, mode: str) -> int:
    if mode == "normal" and os.name == "nt":
        ctypes.windll.user32.MessageBoxW(None, message, "校园网", 0x10)
    elif sys.stderr is not None:
        print(message, file=sys.stderr)
    return 1


def _offer_webview2_download(mode: str) -> int:
    message = "电脑缺少显示窗口所需的 Microsoft Edge WebView2 Runtime。"
    if mode != "normal" or os.name != "nt":
        return _startup_error(message, mode)
    # Yes/No buttons with an information icon. The return value 6 means Yes.
    question = message + "\n\n是否打开微软官方下载页面？安装后请重新打开校园网。"
    if ctypes.windll.user32.MessageBoxW(None, question, "校园网", 0x04 | 0x40) == 6:
        webbrowser.open(WEBVIEW2_DOWNLOAD_URL)
    return 1


def load_library(assets: Path) -> ctypes.CDLL:
    dll = ctypes.CDLL(str(assets / "szu_webview.dll"))
    dll.szu_ui_run.argtypes = [ctypes.c_char_p, ctypes.c_char_p, _MESSAGE_CALLBACK, ctypes.c_int]
    dll.szu_ui_run.restype = ctypes.c_int
    dll.szu_ui_post.argtypes = [ctypes.c_char_p]
    dll.szu_ui_post.restype = ctypes.c_int
    dll.szu_ui_close.argtypes = []
    dll.szu_ui_close.restype = None
    return dll


def _run(html: bytes, dll: ctypes.CDLL, profile: Path, handler: Handler, mode: str) -> int:
    profile.mkdir(parents=True, exist_ok=True)
    while True:
        started = time.monotonic()
        code, rendered = show_window(html, dll, profile, handler, mode)
        # Recovery runs in this process, so a crashed page must not end it. A page
        # that keeps crashing right after it opens is reported instead.
        if (
            mode != "normal" or code != RENDERER_FAILED or not rendered
            or time.monotonic() - started < RENDERER_RESTART_SECONDS
        ):
            break
    if code == SHOWN_EXISTING:
        return 0
    if code == ALREADY_RUNNING:
        return _startup_error("校园网已在运行，但无法显示窗口。请从系统托盘打开。", mode)
    if code == RUNTIME_MISSING:
        return _offer_webview2_download(mode)
    if code:
        return _startup_error(f"校园网窗口未能启动（WebView2 错误 {code}）。", mode)
    if mode == "self-test" and not rendered:
        return _startup_error("TypeScript 界面未完成离线状态检查。", mode)
    return 0


def show_window(
    html: bytes, dll: ctypes.CDLL, profile: Path, handler: Handler, mode: str,
) -> tuple[int, bool]:
    """Run one native window. Return its exit code and whether its page rendered."""
    rendered = threading.Event()

    def on_ready() -> None:
        rendered.set()
        if mode == "self-test":
            dll.szu_ui_close()

    bridge = WindowBridge(handler, dll.szu_ui_post, on_ready)
    callback = _MESSAGE_CALLBACK(bridge.receive)
    deadline = None
    if mode == "self-test":
        deadline = threading.Timer(30, dll.szu_ui_close)
        deadline.daemon = True
        deadline.start()
    try:
        code = dll.szu_ui_run(html, str(profile).encode("utf-8"), callback, int(mode == "normal"))
    finally:
        if deadline:
            deadline.cancel()
        bridge.close()
    return code, rendered.is_set()


def run_window(on_request: Handler, *, mode: str = "normal") -> int:
    if os.name != "nt":
        return _startup_error("此桌面窗口需要 Windows。", mode)
    assets = _resource_dir()
    try:
        html = (assets / "ui/index.html").read_bytes()
        dll = load_library(assets)
        run = partial(_run, html, dll, handler=on_request, mode=mode)
        if mode in {"self-test", "review"}:
            with tempfile.TemporaryDirectory(prefix="szu-webview-", ignore_cleanup_errors=True) as folder:
                return run(Path(folder))
        return run(Path(os.environ["LOCALAPPDATA"]) / "SZUNET" / "WebView2")
    except (OSError, KeyError, AttributeError):
        return _startup_error("无法加载校园网界面文件或 WebView2 组件。请检查应用包是否完整。", mode)
