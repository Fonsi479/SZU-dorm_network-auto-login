from __future__ import annotations

import json
import subprocess
import sys
import threading
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

from apps.windows_desktop import desktop_backend as desktop
from apps.windows_desktop import szu_windows_desktop as entry
from src.szu_netlogin.config import _parse_yaml, load_config, validate_config
from src.szu_netlogin.contracts import AuthOutcome, AuthResult

BACKEND = "apps.windows_desktop.desktop_backend"


def snapshot(
    network: str = "dorm",
    state: str = "offline",
    count: int | None = 2,
    *,
    generation: int = 0,
    paused: bool = False,
    error: str | None = None,
) -> dict:
    def provider(enabled: bool, current_state: str, account: str) -> dict:
        return {
            "enabled": enabled,
            "state": current_state,
            "account": account,
            "accountMatch": current_state == "online",
            "errorCode": error,
            "onlineDeviceCount": count,
            "onlineDeviceLimit": 3,
        }

    return {
        "networkContext": network,
        "paused": paused,
        "pauseDescription": "手动暂停" if paused else "",
        "autoLoginProvider": network if state == "offline" and network in desktop.PROVIDERS else None,
        "providers": {
            "dorm": provider(True, state if network == "dorm" else "blocked", "1***8"),
            "teaching": provider(True, state if network == "teaching" else "blocked", "9***2@xyw"),
        },
        "generation": generation,
    }


class WindowsStartupTests(unittest.TestCase):
    def test_startup_detection_and_removal_are_idempotent(self) -> None:
        with TemporaryDirectory() as temp_dir:
            startup_dir = Path(temp_dir)
            link = desktop.get_windows_startup_link(startup_dir)
            self.assertFalse(desktop.is_windows_startup_enabled(startup_dir))
            link.touch()
            self.assertTrue(desktop.is_windows_startup_enabled(startup_dir))
            self.assertFalse(desktop.set_windows_startup_enabled(False, startup_dir))
            self.assertFalse(link.exists())
            self.assertFalse(desktop.set_windows_startup_enabled(False, startup_dir))

    def test_startup_install_uses_hidden_powershell_and_verifies_link(self) -> None:
        with TemporaryDirectory() as temp_dir:
            startup_dir = Path(temp_dir) / "Startup"
            launcher = (Path("C:/Python/pythonw.exe"), '"C:/SZUNET/client.py"', Path("C:/SZUNET"))

            def fake_run(command, **kwargs):
                self.assertEqual(command[0], "powershell")
                self.assertIn("-NonInteractive", command)
                env = kwargs["env"]
                Path(env["SZU_STARTUP_LINK"]).touch()
                self.assertEqual(env["SZU_STARTUP_TARGET"], str(launcher[0]))
                self.assertEqual(env["SZU_STARTUP_ARGS"], launcher[1])
                self.assertEqual(env["SZU_STARTUP_WORKDIR"], str(launcher[2]))
                self.assertEqual(kwargs["timeout"], 15)
                return subprocess.CompletedProcess(command, 0, "", "")

            with patch(BACKEND + ".run_subprocess_hidden", side_effect=fake_run) as run_hidden:
                self.assertTrue(desktop.set_windows_startup_enabled(True, startup_dir, launcher))
            self.assertTrue(desktop.get_windows_startup_link(startup_dir).is_file())
            run_hidden.assert_called_once()

    def test_startup_install_reports_powershell_failure(self) -> None:
        with TemporaryDirectory() as temp_dir:
            launcher = (Path("C:/Python/pythonw.exe"), "", Path("C:/SZUNET"))
            failed = subprocess.CompletedProcess(["powershell"], 1, "", "access denied")
            with patch(BACKEND + ".run_subprocess_hidden", return_value=failed):
                with self.assertRaisesRegex(RuntimeError, "access denied"):
                    desktop.set_windows_startup_enabled(True, Path(temp_dir), launcher)


class DesktopBackendTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.config_path = Path(temp.name) / "config.yaml"
        self.service = Mock(generation=0)
        self.service.status.return_value = snapshot()
        self.service.recover_automatically.return_value = AuthResult(AuthOutcome.UNCHANGED, "dorm")
        self.now = [100.0]
        self.route = "172.24.1.2"
        self.fake_log = Mock()
        for name, value in (
            ("credential_backend_status", (True, "Windows 凭据管理器")),
            ("is_windows_startup_enabled", False),
            ("is_paused", False),
            ("describe_pause_state", ""),
            ("get_logger", self.fake_log),
        ):
            patcher = patch(f"{BACKEND}.{name}", return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.backend = desktop.DesktopBackend(
            entry.APP_VERSION, service=self.service, config_path=self.config_path, clock=lambda: self.now[0],
            route_source=lambda: self.route,
        )
        self.addCleanup(self.backend.close)

    def request(self, command: str, **args) -> dict:
        return self.backend.request(command, args)

    def test_first_start_creates_configuration_without_probing(self) -> None:
        self.assertTrue(self.config_path.is_file())
        self.service.status.assert_not_called()
        state = self.backend.state()
        self.assertEqual(state["providers"]["dorm"]["account"], "未设置")
        self.assertEqual(state["networkContext"], "unknown")
        self.assertTrue(state["credentialAvailable"])

    def test_refresh_uses_product_status_without_extra_probe(self) -> None:
        self.service.status.return_value = snapshot("teaching", "offline", 0)
        self.assertTrue(self.request("refresh")["success"])
        self.service.status.assert_called_once_with()
        self.service.recover_automatically.assert_not_called()
        state = self.backend.state()
        self.assertEqual(state["networkContext"], "teaching")
        self.assertEqual(state["providers"]["teaching"]["state"], "offline")
        self.assertEqual(state["providers"]["teaching"]["account"], "9***2")
        self.assertEqual(state["providers"]["teaching"]["onlineDeviceCount"], 0)
        self.assertTrue(state["updatedAt"])

    def test_refresh_distinguishes_other_online_session_from_this_device(self) -> None:
        status = snapshot("dorm", "online")
        status["providers"]["dorm"]["accountMatch"] = False
        self.service.status.return_value = status
        self.assertTrue(self.request("refresh")["success"])
        self.assertEqual(self.backend.state()["providers"]["dorm"]["state"], "otherSession")
        self.assertTrue(desktop.should_start_auto_login(status))

    def test_refresh_failure_keeps_last_state_and_retries(self) -> None:
        self.assertTrue(self.request("refresh")["success"])
        initial = self.backend.state()
        self.service.status.side_effect = [RuntimeError("untrusted response"), snapshot("dorm", "online")]
        self.assertFalse(self.request("refresh")["success"])
        self.assertEqual(self.backend.state()["updatedAt"], initial["updatedAt"])
        self.assertNotIn("untrusted response", json.dumps(self.backend.state()))
        self.assertTrue(self.backend.state()["error"])
        self.now[0] += desktop.STATUS_REFRESH_SECONDS
        self.backend._watchdog_tick()
        self.assertIsNone(self.backend.state()["error"])
        self.assertEqual(self.service.status.call_count, 3)

    def test_transient_generation_failure_never_publishes_fake_provider_off_state(self) -> None:
        self.assertTrue(self.request("refresh")["success"])
        self.service.status.return_value = snapshot("unknown", "blocked", error="ENV_NETWORK_CHANGED")
        self.assertEqual(self.request("refresh")["code"], "ENV_NETWORK_CHANGED")
        self.assertTrue(self.backend.state()["providers"]["dorm"]["enabled"])
        self.assertEqual(self.backend.state()["networkContext"], "dorm")

    def test_background_recovery_is_not_a_manual_busy_state(self) -> None:
        self.service.status.return_value = snapshot("dorm", "online")
        self.assertTrue(self.request("refresh")["success"])
        started = threading.Event()
        release = threading.Event()

        def recover():
            started.set()
            release.wait(3)
            return AuthResult(AuthOutcome.UNCHANGED, "dorm", error_code="SESSION_ONLINE")

        self.service.recover_automatically.side_effect = recover
        self.now[0] += 6
        worker = threading.Thread(target=self.backend._watchdog_tick)
        worker.start()
        try:
            self.assertTrue(started.wait(2))
            self.assertFalse(self.backend.state()["busy"])
            self.assertEqual(self.request("login")["code"], "OPERATION_IN_PROGRESS")
            self.service.login.assert_not_called()
        finally:
            release.set()
            worker.join(3)
        self.assertFalse(worker.is_alive())

    def tick(self, seconds: int = 1) -> int:
        """Run one watchdog tick per second and return the recoveries started."""
        before = self.service.recover_automatically.call_count
        for _ in range(seconds):
            self.now[0] += 1
            self.backend._watchdog_tick()
        return self.service.recover_automatically.call_count - before

    def test_failed_checks_repeat_every_thirty_seconds_and_log_once(self) -> None:
        self.service.status.return_value = snapshot("dorm", "online")
        self.service.recover_automatically.return_value = AuthResult(
            AuthOutcome.BLOCKED, "dorm", error_code="NET_CAMPUS_EGRESS_UNAVAILABLE",
        )
        self.tick(10)
        logged = len(self.backend.state()["logs"])
        self.assertEqual(self.tick(600), 20)
        self.assertEqual(len(self.backend.state()["logs"]), logged)

    def test_new_route_waits_ten_seconds_then_recovers_once(self) -> None:
        self.tick(20)
        self.service.network_changed.assert_not_called()
        self.route = "172.24.9.9"
        self.assertEqual(self.tick(10), 0)
        self.service.network_changed.assert_called_once_with()
        self.assertEqual(self.tick(1), 1)
        self.assertEqual(self.tick(20), 0)

    def test_route_changes_during_the_wait_do_not_extend_it(self) -> None:
        self.tick(20)
        for self.route in ("172.24.9.1", "172.24.9.2"):
            self.assertEqual(self.tick(5), 0)
        self.assertEqual(self.tick(1), 1)
        self.assertEqual(self.service.network_changed.call_count, 2)

    def test_the_wait_starts_when_a_lost_route_returns(self) -> None:
        self.tick(20)
        self.service.status.return_value = snapshot("nonCampus", "unknown")
        self.route = ""
        self.assertEqual(self.tick(60), 0)
        self.service.status.return_value = snapshot()
        self.route = "172.24.1.2"
        self.assertEqual(self.tick(10), 0)
        self.assertEqual(self.tick(1), 1)

    def test_resume_from_sleep_waits_without_reporting_a_network_change(self) -> None:
        self.tick(20)
        self.now[0] += 3_600
        self.assertEqual(self.tick(10), 0)
        self.assertEqual(self.tick(1), 1)
        self.service.network_changed.assert_not_called()

    def test_a_long_manual_operation_is_not_a_resume(self) -> None:
        self.tick(20)
        with self.backend._operation:
            self.assertEqual(self.tick(30), 0)
        self.assertEqual(self.tick(1), 1)

    def test_close_cancels_operations_and_rejects_further_commands(self) -> None:
        self.backend.close()
        self.backend.close()
        self.service.cancel_pending_operations.assert_called_once_with()
        self.assertEqual(self.request("login")["code"], "OPERATION_CANCELLED")
        self.service.login.assert_not_called()

    def test_close_during_refresh_does_not_publish_stale_snapshot(self) -> None:
        started = threading.Event()
        release = threading.Event()
        result = []

        def probe():
            started.set()
            release.wait(3)
            return snapshot("dorm", "online")

        self.service.status.side_effect = probe
        self.service.cancel_pending_operations.side_effect = release.set
        worker = threading.Thread(target=lambda: result.append(self.request("refresh")))
        worker.start()
        try:
            self.assertTrue(started.wait(2))
            self.backend.close()
        finally:
            release.set()
            worker.join(3)
        self.assertFalse(worker.is_alive())
        self.assertEqual(result[0]["code"], "OPERATION_CANCELLED")
        self.assertEqual(self.backend.state()["networkContext"], "unknown")
        self.assertFalse(self.backend.state()["refreshing"])

    def test_logout_requires_confirmation_and_persists_pause_before_request(self) -> None:
        self.service.logout.return_value = AuthResult(AuthOutcome.SUCCEEDED, "dorm")
        self.assertEqual(self.request("logout")["code"], "INVALID_REQUEST")
        self.assertEqual(self.request("logout", confirmed=True)["code"], "PAUSE_FAILED")
        self.service.logout.assert_not_called()
        with patch(BACKEND + ".is_paused", return_value=True):
            self.assertTrue(self.request("logout", confirmed=True)["success"])
        self.assertEqual(self.service.method_calls[-2:], [call.pause(), call.logout("auto")])
        self.assertTrue(self.backend.state()["paused"])

    def test_full_device_list_still_runs_normal_manual_login(self) -> None:
        self.service.status.return_value = snapshot("dorm", "offline", 3)
        self.assertTrue(self.request("refresh")["success"])
        self.service.login.return_value = AuthResult(AuthOutcome.SUCCEEDED, "dorm")
        self.assertTrue(self.request("login")["success"])
        self.service.login.assert_called_once_with("auto", manual=True)

    def test_device_limit_rejection_does_not_offer_or_permit_a_second_login(self) -> None:
        self.service.login.return_value = AuthResult(
            AuthOutcome.FAILED, "dorm", error_code="AUTH_DEVICE_LIMIT",
            online_device_count=3, online_device_limit=3,
        )
        response = self.request("login")
        self.assertFalse(response["success"])
        self.assertEqual(response["code"], "AUTH_DEVICE_LIMIT")
        self.assertIn("服务器", response["message"])
        self.assertEqual(self.request("forceLogin", confirmed=True)["code"], "INVALID_REQUEST")
        self.service.login.assert_called_once_with("auto", manual=True)
        self.service.force_login.assert_not_called()

    def test_old_switch_command_is_not_a_desktop_action(self) -> None:
        self.assertEqual(self.request("forceLogin", confirmed=True)["code"], "INVALID_REQUEST")
        self.assertNotIn("forceLogin", desktop.COMMAND_FIELDS)
        self.service.force_login.assert_not_called()

    def test_settings_and_account_changes_preserve_device_data_privacy(self) -> None:
        self.assertTrue(self.request("setAccount", provider="dorm", account="10000008")["success"])
        self.assertTrue(self.request("setProvider", provider="teaching", enabled=True)["success"])
        config = load_config(self.config_path)
        self.assertEqual(config["user"]["username"], "10000008")
        state = self.backend.state()
        self.assertTrue(state["providers"]["teaching"]["enabled"])
        self.assertEqual(state["providers"]["dorm"]["account"], "1***8")
        self.assertNotIn("10000008", json.dumps(state))
        self.assertEqual(self.service.network_changed.call_count, 2)

    def test_keeps_password_inside_credential_operation_and_sanitizes_failure(self) -> None:
        self.request("setAccount", provider="dorm", account="10000008")
        value = "synthetic-example"
        with patch(BACKEND + ".set_provider_password") as write:
            self.assertTrue(self.request("setPassword", provider="dorm", password=value)["success"])
            self.assertEqual(write.call_args.args[1:], ("dorm", value))
            write.side_effect = RuntimeError(value)
            failure = self.request("setPassword", provider="dorm", password=value)
        self.assertEqual(failure["code"], "INTERNAL_ERROR")
        self.assertNotIn(value, str(self.backend.state()))
        self.assertNotIn(value, str(self.fake_log.mock_calls))
        self.assertNotIn(value, self.config_path.read_text(encoding="utf-8"))

    def test_invalid_types_and_extra_args_are_rejected(self) -> None:
        invalid = [
            ("setProvider", {"provider": "auto", "enabled": True}),
            ("setStartup", {"enabled": 1}),
            ("setPassword", {"provider": "dorm", "password": "bad\0input"}),
            ("setAccount", {"provider": "teaching", "account": " \t "}),
            ("openConfig", {"path": "untrusted.exe"}),
            ("login", {"password": "not-supported"}),
        ]
        for command, args in invalid:
            with self.subTest(command=command):
                self.assertEqual(self.backend.request(command, args)["code"], "INVALID_REQUEST")
        self.assertEqual(self.service.method_calls, [])


class DesktopSchedulerTests(unittest.TestCase):
    def test_dorm_watchdog_checks_both_offline_and_portal_online(self) -> None:
        self.assertTrue(desktop.should_start_auto_login(snapshot("dorm", "offline")))
        self.assertTrue(desktop.should_start_auto_login(snapshot("dorm", "online")))
        self.assertTrue(desktop.should_start_auto_login(snapshot("dorm", "unknown")))
        self.assertFalse(desktop.should_start_auto_login(snapshot("nonCampus", "offline")))
        self.assertFalse(desktop.should_start_auto_login(snapshot("dorm", "offline", paused=True)))

    def test_full_device_budget_allows_credential_free_recovery_check(self) -> None:
        self.assertTrue(desktop.should_start_auto_login(snapshot("dorm", "offline", 3)))

    def test_teaching_watchdog_requires_one_verified_enabled_provider(self) -> None:
        self.assertTrue(desktop.should_start_auto_login(snapshot("teaching", "offline")))
        self.assertFalse(desktop.should_start_auto_login(snapshot("teaching", "online")))
        self.assertFalse(desktop.should_start_auto_login(snapshot("ambiguous", "offline")))
        status = snapshot("teaching", "offline")
        status["providers"]["teaching"]["enabled"] = False
        self.assertFalse(desktop.should_start_auto_login(status))

    def test_offline_transition_can_open_one_immediate_attempt(self) -> None:
        now = [100.0]
        schedule = desktop.AutoLoginBackoff((120, 300), 60, clock=lambda: now[0])
        self.assertFalse(schedule.consume_if_due())
        schedule.allow_immediate_attempt()
        self.assertTrue(schedule.consume_if_due())
        self.assertFalse(schedule.consume_if_due())

    def test_failure_backoff_uses_two_then_five_minutes_and_success_returns_to_thirty_seconds(self) -> None:
        now = [100.0]
        schedule = desktop.AutoLoginBackoff((120, 300, 600, 900), 0, clock=lambda: now[0])
        self.assertTrue(schedule.consume_if_due())
        schedule.record_failure()
        self.assertEqual(schedule.current_interval_seconds, 120)
        now[0] += 120
        self.assertTrue(schedule.consume_if_due())
        schedule.record_failure()
        self.assertEqual(schedule.current_interval_seconds, 300)
        schedule.record_success()
        self.assertEqual(schedule.current_interval_seconds, 30)


class WindowsDesktopEntryTests(unittest.TestCase):
    def test_frozen_self_test_checks_embedded_config_without_network(self) -> None:
        self.assertEqual(entry.run_frozen_self_test(), 0)

    def test_control_dispatch_remains_available(self) -> None:
        with patch("src.szu_netlogin.control.main", return_value=4) as control:
            self.assertEqual(entry.main([entry.CONTROL_DISPATCH_ARG, "status"]), 4)
            control.assert_called_once_with(["status"])

    def test_offline_review_aliases_run_without_a_live_backend(self) -> None:
        snapshots = []

        def fake_window(request, *, mode):
            self.assertEqual(mode, "review")
            snapshots.append(request("state", {}))
            self.assertTrue(request("setStartup", {"enabled": True})["success"])
            self.assertTrue(request("setPassword", {"provider": "dorm", "password": "synthetic"})["success"])
            self.assertTrue(request("openLog", {})["success"])
            return 0

        mock_host = SimpleNamespace(run_window=fake_window)
        with (
            patch.dict(sys.modules, {"apps.windows_desktop.webview_host": mock_host}),
            patch(BACKEND + ".get_process_service") as service,
            patch(BACKEND + ".set_windows_startup_enabled") as startup,
            patch(BACKEND + ".set_provider_password") as password,
            patch(BACKEND + ".open_path_with_default_app") as opener,
        ):
            self.assertEqual(entry.main(["--ui-review"]), 0)
            self.assertEqual(entry.main(["--offline-ui-review"]), 0)
        for mock in (service, startup, password, opener):
            mock.assert_not_called()
        self.assertEqual(len(snapshots), 2)
        self.assertTrue(all(state["startupEnabled"] is False for state in snapshots))

    def test_fallback_config_matches_schema(self) -> None:
        config = _parse_yaml(desktop.DEFAULT_CONFIG_TEMPLATE)
        config["user"]["username"] = "12345678"
        validate_config(config)
        self.assertEqual(config["network"]["campus_source_networks"], ["172.16.0.0/12"])
        self.assertNotIn("campus_source_cidrs", config["network"])

    def test_config_initialization_does_not_overwrite_existing_user_file(self) -> None:
        with TemporaryDirectory() as temp:
            target = Path(temp) / "config.yaml"
            target.write_text("existing", encoding="utf-8")
            desktop.create_config_from_example(target)
            self.assertEqual(target.read_text(encoding="utf-8"), "existing")


if __name__ == "__main__":
    unittest.main()
