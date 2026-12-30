#!/usr/bin/env python3
"""Exercise close-to-tray and single-instance behaviour of the native window.

Windows only. Uses the in-memory review data, so it sends no network request
and reads no credential. Build the UI and `szu_webview.dll` first.
"""

from __future__ import annotations

import ctypes
import os
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from apps.windows_desktop import webview_host as host  # noqa: E402
from apps.windows_desktop.desktop_backend import DesktopBackend  # noqa: E402

WINDOW_CLASS = "SZUNET-Desktop"
WM_CLOSE = 0x0010
SECOND = "--second-launch"


def wait_for(condition: Callable[[], object], label: str, seconds: float = 20) -> None:
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > deadline:
            raise AssertionError("timed out: " + label)
        time.sleep(0.1)


def drive(user32, dll, page_requests: list[str]) -> None:
    # The page polls once a second. Its second request follows the document load.
    wait_for(lambda: page_requests.count("state") >= 2, "page loaded")
    window = user32.FindWindowW(WINDOW_CLASS, None)
    assert window, "resident window not found"

    def hide(label: str) -> None:
        user32.PostMessageW(window, WM_CLOSE, 0, 0)
        wait_for(lambda: not user32.IsWindowVisible(window), label)
        time.sleep(0.5)
        assert user32.IsWindow(window), label + ": the program ended instead of hiding"

    hide("first close")
    second = subprocess.run([sys.executable, __file__, SECOND], timeout=60, check=False)
    assert second.returncode == host.SHOWN_EXISTING, f"second launch returned {second.returncode}"
    wait_for(lambda: user32.IsWindowVisible(window), "second launch shows the first window")
    hide("second close")
    dll.szu_ui_close()


def main() -> int:
    if os.name != "nt":
        print("This check needs Windows.", file=sys.stderr)
        return 1
    user32 = ctypes.WinDLL("user32")
    user32.FindWindowW.restype = ctypes.c_void_p
    for function in (user32.IsWindow, user32.IsWindowVisible):
        function.argtypes = [ctypes.c_void_p]
    user32.PostMessageW.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_size_t, ctypes.c_ssize_t]
    second = SECOND in sys.argv[1:]
    if not second and not user32.FindWindowW("Shell_TrayWnd", None):
        print("SKIPPED: this session has no taskbar, so the tray cannot be tested.")
        return 0

    assets = ROOT / "build" / "windows-assets"
    dll = host.load_library(assets)
    backend = DesktopBackend("smoke", mode="review")
    page_requests: list[str] = []
    failures: list[BaseException] = []

    def handle(command, args):
        page_requests.append(command)
        return backend.request(command, args)

    def check() -> None:
        try:
            drive(user32, dll, page_requests)
        except BaseException as error:
            failures.append(error)
            dll.szu_ui_close()

    if not second:
        threading.Thread(target=check, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory(prefix="szu-tray-", ignore_cleanup_errors=True) as folder:
            code, rendered = host.show_window(
                (assets / "ui/index.html").read_bytes(), dll, Path(folder), handle, "normal"
            )
    finally:
        backend.close()
    if second:
        return code
    if failures:
        raise failures[0]
    assert (code, rendered) == (0, True), f"window ended with {code}, rendered={rendered}"
    print("Tray checks passed: hide, second launch, hide again, quit.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
