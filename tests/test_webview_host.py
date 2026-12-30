import json
from pathlib import Path
from queue import Queue
from tempfile import TemporaryDirectory
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from apps.windows_desktop import webview_host as host
from apps.windows_desktop.webview_host import WindowBridge


class WindowBridgeTests(unittest.TestCase):
    def bridge(self, handler):
        replies = Queue()
        ready = threading.Event()
        bridge = WindowBridge(handler, lambda raw: replies.put(json.loads(raw)), ready.set)
        self.addCleanup(bridge.close)
        return bridge, replies, ready

    @staticmethod
    def send(bridge, request_id, command, **args):
        bridge.receive(json.dumps({"id": request_id, "command": command, "args": args}).encode())

    def test_background_action_allows_status_and_blocks_duplicate_submission(self):
        started, release = threading.Event(), threading.Event()

        def handle(command, _args):
            if command == "login":
                started.set()
                self.assertTrue(release.wait(2))
            return {"command": command}

        bridge, replies, _ = self.bridge(handle)
        self.addCleanup(release.set)
        self.send(bridge, 1, "login")
        self.assertTrue(started.wait(2))
        self.send(bridge, 2, "login")
        self.assertEqual(replies.get(timeout=2), {"id": 2, "ok": False, "error": "已有操作正在进行"})
        self.send(bridge, 3, "state")
        self.assertEqual(replies.get(timeout=2), {"id": 3, "ok": True, "value": {"command": "state"}})
        release.set()
        self.assertTrue(replies.get(timeout=2)["ok"])

    def test_password_failure_does_not_expose_exception_or_arguments(self):
        def fail(_command, args):
            raise ValueError(args["password"])

        bridge, replies, _ = self.bridge(fail)
        self.send(bridge, 1, "setPassword", provider="dorm", password="test-only")
        self.assertEqual(replies.get(timeout=2), {"id": 1, "ok": False, "error": "操作失败，请查看诊断"})

    def test_ready_requires_both_views_and_never_invokes_controller(self):
        calls = []
        bridge, replies, ready = self.bridge(lambda command, _: calls.append(command))
        self.send(bridge, 1, "ready", overview=True, diagnostics=False)
        self.assertFalse(replies.get(timeout=2)["value"]["accepted"])
        self.assertFalse(ready.is_set())
        self.send(bridge, 2, "ready", overview=True, diagnostics=True)
        self.assertFalse(replies.get(timeout=2)["value"]["accepted"])
        self.assertFalse(ready.is_set())
        self.send(bridge, 3, "ready", painted=True, overview=True, diagnostics=True)
        self.assertTrue(ready.wait(2))
        self.assertTrue(replies.get(timeout=2)["value"]["accepted"])
        self.assertEqual(calls, [])


class WindowLifetimeTests(unittest.TestCase):
    READY = json.dumps({
        "id": 1, "command": "ready", "args": {"painted": True, "overview": True, "diagnostics": True},
    }).encode()

    def run_host(self, *windows, mode="normal"):
        """Each window is (exit code, page rendered, seconds it stayed open)."""
        now, results = [0.0], iter(windows)

        def szu_ui_run(_html, _profile, callback, _resident):
            code, rendered, seconds = next(results)
            if rendered:
                callback(self.READY)
            now[0] += seconds
            return code

        dll = SimpleNamespace(szu_ui_run=Mock(side_effect=szu_ui_run), szu_ui_post=Mock(), szu_ui_close=Mock())
        with TemporaryDirectory() as folder, \
                patch.object(host, "_startup_error", return_value=1) as error, \
                patch.object(host.time, "monotonic", side_effect=lambda: now[0]):
            result = host._run(b"<html>", dll, Path(folder), Mock(), mode)
        return result, dll.szu_ui_run, error

    def test_only_the_normal_client_stays_resident(self):
        for mode, resident in (("normal", 1), ("review", 0), ("self-test", 0)):
            with self.subTest(mode):
                result, run, _ = self.run_host((0, True, 5), mode=mode)
                self.assertEqual((result, run.call_args.args[3]), (0, resident))

    def test_second_launch_that_shows_the_first_window_is_not_an_error(self):
        result, run, error = self.run_host((host.SHOWN_EXISTING, False, 0))
        self.assertEqual((result, run.call_count), (0, 1))
        error.assert_not_called()

    def test_unreachable_running_client_is_reported(self):
        result, _, error = self.run_host((host.ALREADY_RUNNING, False, 3))
        self.assertEqual(result, 1)
        self.assertIn("已在运行", error.call_args.args[0])

    def test_a_crashed_page_reopens_without_ending_the_process(self):
        result, run, error = self.run_host((host.RENDERER_FAILED, True, 3_600), (0, True, 5))
        self.assertEqual((result, run.call_count), (0, 2))
        error.assert_not_called()

    def test_a_page_that_keeps_crashing_is_reported(self):
        for name, windows, mode in (
            ("right after opening", [(host.RENDERER_FAILED, True, 5)], "normal"),
            ("never rendered", [(host.RENDERER_FAILED, False, 3_600)], "normal"),
            ("review mode", [(host.RENDERER_FAILED, True, 3_600)], "review"),
        ):
            with self.subTest(name):
                result, run, error = self.run_host(*windows, mode=mode)
                self.assertEqual((result, run.call_count, error.call_count), (1, 1, 1))

    def test_missing_webview2_offers_the_official_download(self):
        windll = Mock()
        for answer, opened in ((6, 1), (7, 0)):
            with self.subTest(answer=answer), \
                    patch.object(host.os, "name", "nt"), \
                    patch.object(host.ctypes, "windll", windll, create=True), \
                    patch.object(host.webbrowser, "open") as browser:
                windll.user32.MessageBoxW.return_value = answer
                self.assertEqual(host._offer_webview2_download("normal"), 1)
                self.assertEqual(browser.call_count, opened)
                if opened:
                    browser.assert_called_once_with(host.WEBVIEW2_DOWNLOAD_URL)
