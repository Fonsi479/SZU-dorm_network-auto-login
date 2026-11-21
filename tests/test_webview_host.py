import json
from queue import Queue
import threading
import unittest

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
