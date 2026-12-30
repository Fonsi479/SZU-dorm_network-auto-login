"""State and Windows operations for the desktop renderer."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import threading
import time
from collections import deque
from collections.abc import Callable
from datetime import datetime
from pathlib import Path
from typing import Any

from src.szu_netlogin.config import (
    DEFAULT_CONFIG_PATH, ConfigError, _parse_yaml, load_config,
    provider_configuration,
)
from src.szu_netlogin.contracts import AuthOutcome, AuthResult
from src.szu_netlogin.diagnostic_report import create_diagnostic_report
from src.szu_netlogin.logger import LOG_FILE, get_logger
from src.szu_netlogin.password_store import credential_backend_status, set_provider_password
from src.szu_netlogin.platform_paths import open_path_with_default_app, run_subprocess_hidden
from src.szu_netlogin.portal_detect import current_route_source
from src.szu_netlogin.state import describe_pause_state, is_paused
from src.szu_netlogin.windows_product import (
    WindowsCampusService, get_process_service, set_provider_account, set_provider_enabled,
)

STATUS_REFRESH_SECONDS = 30
WATCHDOG_INTERVAL_SECONDS = 1
AUTO_LOGIN_INITIAL_DELAY_SECONDS = 5
# The shared core owns the login cooldown, failure backoff and fatal fuse. A second
# backoff here would delay the read-only checks that notice a dropped session, so
# every outcome is checked again at the normal interval, as on macOS.
AUTO_LOGIN_RETRY_SECONDS = (STATUS_REFRESH_SECONDS,)
# Logging in while an adapter is still settling fails and starts a cooldown of two
# minutes or more. Wait once after a new route or a resume, as on macOS.
NETWORK_SETTLE_SECONDS = 10
RESUME_GAP_SECONDS = 10
USERNAME_PLACEHOLDER = "你的校园卡号，不要写密码"
STARTUP_LINK_NAME = "SZU Campus Network.lnk"
MAX_LOG_LINES = 80
PROVIDERS = ("dorm", "teaching")
NETWORK_CONTEXTS = frozenset({"dorm", "teaching", "ambiguous", "nonCampus", "unknown"})
SESSION_STATES = frozenset({"online", "offline", "unknown", "blocked", "disabled"})
ERROR_CODE = re.compile(r"[A-Z][A-Z0-9_]{0,95}")
MASKED_ACCOUNT = re.compile(r"(?:.\*{3}.|\*{4})")

def get_windows_startup_dir() -> Path:
    appdata = Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming")
    return appdata / "Microsoft" / "Windows" / "Start Menu" / "Programs" / "Startup"


def get_windows_startup_link(startup_dir: Path | None = None) -> Path:
    return (startup_dir or get_windows_startup_dir()) / STARTUP_LINK_NAME


def is_windows_startup_enabled(startup_dir: Path | None = None) -> bool:
    return get_windows_startup_link(startup_dir).is_file()


def get_windows_launcher() -> tuple[Path, str, Path]:
    if getattr(sys, "frozen", False):
        executable = Path(sys.executable).resolve()
        return executable, "", executable.parent

    script_path = Path(__file__).with_name("szu_windows_desktop.py").resolve()
    executable = Path(sys.executable).resolve()
    pythonw = executable.with_name("pythonw.exe")
    if pythonw.is_file():
        executable = pythonw
    return executable, f'"{script_path}"', script_path.parents[2]


def set_windows_startup_enabled(
    enabled: bool,
    startup_dir: Path | None = None,
    launcher: tuple[Path, str, Path] | None = None,
) -> bool:
    startup_link = get_windows_startup_link(startup_dir)
    if not enabled:
        try:
            startup_link.unlink()
        except FileNotFoundError:
            pass
        if startup_link.exists():
            raise RuntimeError(f"无法移除开机自启快捷方式：{startup_link}")
        return False

    startup_link.parent.mkdir(parents=True, exist_ok=True)
    executable, arguments, working_directory = launcher or get_windows_launcher()
    env = os.environ.copy()
    env.update(
        {
            "SZU_STARTUP_LINK": str(startup_link),
            "SZU_STARTUP_TARGET": str(executable),
            "SZU_STARTUP_ARGS": arguments,
            "SZU_STARTUP_WORKDIR": str(working_directory),
        }
    )
    powershell_script = (
        "$w=New-Object -ComObject WScript.Shell;"
        "$s=$w.CreateShortcut($env:SZU_STARTUP_LINK);"
        "$s.TargetPath=$env:SZU_STARTUP_TARGET;"
        "$s.Arguments=$env:SZU_STARTUP_ARGS;"
        "$s.WorkingDirectory=$env:SZU_STARTUP_WORKDIR;"
        "$s.WindowStyle=7;"
        "$s.Save()"
    )
    try:
        result = run_subprocess_hidden(
            [
                "powershell",
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
                powershell_script,
            ],
            env=env,
            check=False,
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=15,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"创建开机自启快捷方式失败：{exc}") from exc

    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "PowerShell 返回失败").strip()[:500]
        raise RuntimeError(f"创建开机自启快捷方式失败：{detail}")
    if not startup_link.is_file():
        raise RuntimeError(f"未能确认开机自启快捷方式已创建：{startup_link}")
    return True


class AutoLoginBackoff:
    def __init__(
        self,
        intervals_seconds: tuple[int, ...],
        initial_delay_seconds: float,
        success_interval_seconds: float = STATUS_REFRESH_SECONDS,
        clock=time.time,
    ) -> None:
        self._intervals = intervals_seconds
        self._clock = clock
        self._failure_index = 0
        self._success_interval_seconds = success_interval_seconds
        self._scheduled_interval_seconds = intervals_seconds[0]
        self._deadline = clock() + initial_delay_seconds

    @property
    def current_interval_seconds(self) -> int:
        return int(self._scheduled_interval_seconds)

    def _step(self, event: str) -> bool:
        from src.szu_netlogin.rust_core import call

        state = call("scheduler." + event, {
            "now": self._clock(),
            "deadline": self._deadline,
            "intervals": self._intervals,
            "index": self._failure_index,
            "interval": self._scheduled_interval_seconds,
            "success_interval": self._success_interval_seconds,
            "advance_before_failure": False,
        })
        self._deadline = state["deadline"]
        self._failure_index = state["index"]
        self._scheduled_interval_seconds = state["interval"]
        return state["due"]

    def consume_if_due(self) -> bool:
        return self._step("consume")

    def record_success(self) -> None:
        self._step("success")

    def record_failure(self) -> None:
        self._step("failure")

    def allow_immediate_attempt(self) -> None:
        self._step("immediate")



def bundled_path(name: str) -> Path:
    if getattr(sys, "frozen", False):
        return Path(getattr(sys, "_MEIPASS", Path(sys.executable).parent)) / name
    return Path(__file__).resolve().parents[2] / name


def create_config_from_example(target: Path) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    source = bundled_path("config.example.yaml")
    template = source.read_text(encoding="utf-8") if source.is_file() else DEFAULT_CONFIG_TEMPLATE
    # The packaged client may be started more than once. Never overwrite
    # another instance's configuration while initializing an empty profile.
    try:
        with target.open("x", encoding="utf-8") as file:
            file.write(template)
    except FileExistsError:
        pass


DEFAULT_CONFIG_TEMPLATE = """schemaVersion: 1

general:
  autoDetect: true
  connectivityProbe: true
  launchAtLogin: false
  paused: false

providers:
  dorm:
    enabled: true
    accountLabel: "你的校园卡号，不要写密码"
    credentialRef: "provider:dorm:primary"
  teaching:
    enabled: false
    accountLabel: "你的校园卡号，不要写密码"
    credentialRef: "provider:teaching:primary"
    accountSuffixMode: "auto"
    customSuffix: ""

auth:
  type: dorm_drcom
  login_url: "http://172.30.255.42:801/eportal/portal/login"
  logout_url: ""
  logout_page_url: ""
  unbind_url: ""
  callback: "dr1003"
  logout_callback: "dr1004"
  logout_js_version: "4.1.3"
  login_method: "1"
  account_prefix: ",1,"
  timeout_seconds: 8

user:
  username: "你的校园卡号，不要写密码"

network:
  portalHost: "net.szu.edu.cn"
  dorm_gateway_hosts:
    - "172.30.255.42"
  campus_wifi_names:
    - "SZU_CTC&CMCC"
  timeout_seconds: 3
  max_test_urls: 3
  campus_source_networks:
    - "172.16.0.0/12"
  test_urls:
    - "http://captive.apple.com/hotspot-detect.html"
    - "http://www.baidu.com/"
    - "https://www.baidu.com/"

security:
  password_source: "keychain"
  keychain_service: "szu-netlogin"
  keychain_account: ""
"""


COMMAND_FIELDS = {
    "state": (),
    "refresh": (),
    "login": (),
    "logout": ("confirmed",),
    "pause": (),
    "resume": (),
    "openConfig": (),
    "openLog": (),
    "report": (),
    "resetPause": (),
    "setProvider": ("provider", "enabled"),
    "setAccount": ("provider", "account"),
    "setPassword": ("provider", "password"),
    "setStartup": ("enabled",),
}
ACTION_LABELS = {
    "refresh": "刷新状态",
    "login": "登录",
    "logout": "退出账号",
    "pause": "暂停自动恢复",
    "resume": "恢复自动恢复",
    "openConfig": "打开配置文件",
    "openLog": "打开日志",
    "report": "生成诊断报告",
    "resetPause": "重置暂停",
    "setProvider": "更新网络开关",
    "setAccount": "更新账号",
    "setPassword": "保存密码",
    "setStartup": "更新开机自启",
}
AUTH_MESSAGES = {
    "SESSION_ONLINE": "本机已登录校园网。",
    "SESSION_OFFLINE": "本机已退出校园网。",
    "AUTH_DEVICE_LIMIT": "校园网服务器因设备数已达上限拒绝了本次登录。",
    "CRED_MISSING": "请先保存当前网络的校园网密码。",
    "AUTH_BAD_PASSWORD": "校园网账号或密码验证失败。",
    "ENV_NON_CAMPUS": "当前没有可验证的校园网络。",
    "ENV_AMBIGUOUS": "检测到多个可能的校园网络。",
    "PROVIDER_DISABLED": "当前网络的登录功能已关闭。",
    "OPERATION_CANCELLED": "操作已取消。",
    "OPERATION_IN_PROGRESS": "已有操作正在执行，请稍后再试。",
    "SESSION_UNKNOWN": "暂时无法确认当前校园网会话。",
    "SRUN_LOGOUT_DISABLED": "教学区暂不支持在客户端退出账号。",
}


def action_result(success: bool, message: str, code: str | None = None) -> dict[str, Any]:
    return {"success": success, "message": message, "code": code}


def auth_result(result: AuthResult, action: str) -> dict[str, Any]:
    success = result.outcome in {AuthOutcome.SUCCEEDED, AuthOutcome.UNCHANGED}
    raw_code = result.error_code or ""
    code = raw_code if ERROR_CODE.fullmatch(raw_code) else None
    fallback = f"{action}完成。" if success else f"{action}未完成，请查看诊断与日志。"
    return action_result(success, AUTH_MESSAGES.get(code, fallback), code)


def _validate_request(command: str, args: dict[str, Any]) -> bool:
    fields = COMMAND_FIELDS.get(command) if isinstance(command, str) else None
    if fields is None or not isinstance(args, dict) or set(args) != set(fields):
        return False
    if "provider" in fields and args["provider"] not in PROVIDERS:
        return False
    if "enabled" in fields and type(args["enabled"]) is not bool:
        return False
    if "confirmed" in fields and args["confirmed"] is not True:
        return False
    if "account" in fields:
        account = args["account"]
        return (
            isinstance(account, str) and 0 < len(account.strip()) <= 128
            and account.strip() != USERNAME_PLACEHOLDER
            and all(char.isprintable() for char in account)
        )
    if "password" in fields:
        password = args["password"]
        return isinstance(password, str) and 0 < len(password) <= 1024 and "\0" not in password
    return True


def _masked_account(account: str) -> str:
    if not account or account == USERNAME_PLACEHOLDER:
        return "未设置"
    local, _, _ = account.partition("@")
    return f"{local[0]}***{local[-1]}" if len(local) > 2 else "****"


def _provider_state(enabled: bool, account: str = "未设置") -> dict[str, Any]:
    return {
        "enabled": enabled,
        "state": "unknown" if enabled else "disabled",
        "account": account,
        "onlineDeviceCount": None,
        "onlineDeviceLimit": None,
    }


def _optional_count(value: Any) -> int | None:
    return value if type(value) is int and value >= 0 else None


def should_start_auto_login(status: dict[str, Any]) -> bool:
    if status.get("paused"):
        return False
    network = status.get("networkContext")
    if network not in PROVIDERS:
        return False
    provider = status["providers"][network]
    if not provider["enabled"]:
        return False
    if network == "dorm":
        # The service runs a source-bound egress probe for portal-online
        # reports. Only the service may authorize credential access.
        return provider["state"] in {"online", "offline", "unknown"}
    return provider["state"] == "offline" and status.get("autoLoginProvider") == "teaching"


class DesktopBackend:
    def __init__(
        self,
        version: str,
        *,
        mode: str = "normal",
        service: WindowsCampusService | None = None,
        config_path: Path = DEFAULT_CONFIG_PATH,
        clock=time.monotonic,
        route_source: Callable[[], str] = current_route_source,
    ) -> None:
        self._mode = mode
        self._clock = clock
        self._route_source = route_source
        self._config_path = config_path
        self._service = (service or get_process_service()) if mode == "normal" else None
        self._state_lock = threading.Lock()
        self._operation = threading.Lock()
        self._closed = threading.Event()
        self._watchdog: threading.Thread | None = None
        self._next_refresh = clock() + 0.1
        self._last_transition: str | None = None
        self._last_route: str | None = None
        self._last_tick = clock()
        self._settle_until: float | None = None
        self._last_recovery_code: str | None = None
        self._status: dict[str, Any] | None = None
        self._logs: deque[str] = deque(maxlen=MAX_LOG_LINES)
        self._schedule = AutoLoginBackoff(
            AUTO_LOGIN_RETRY_SECONDS,
            AUTO_LOGIN_INITIAL_DELAY_SECONDS,
            clock=clock,
        )
        self._state: dict[str, Any] = {
            "version": version,
            "networkContext": "unknown",
            "paused": False,
            "pauseDescription": "",
            "updatedAt": "",
            "busy": False,
            "refreshing": False,
            "startupEnabled": False,
            "credentialAvailable": False,
            "credentialLabel": "Windows 凭据管理器",
            "providers": {"dorm": _provider_state(True), "teaching": _provider_state(False)},
            "error": None,
        }
        if self._service is None:
            self._state.update(
                networkContext="dorm",
                updatedAt=datetime.now().isoformat(timespec="seconds"),
                credentialAvailable=True,
                providers={
                    "dorm": _provider_state(True, "1***8") | {
                        "state": "online", "onlineDeviceCount": 2, "onlineDeviceLimit": 3,
                    },
                    "teaching": _provider_state(False, "2***6"),
                },
            )
            self._add_log("离线演示 · 示例网络状态已加载。")
            return

        available, _ = credential_backend_status()
        self._state.update(
            credentialAvailable=available,
            credentialLabel="Windows 凭据管理器" if available else "Windows 凭据管理器不可用",
        )
        try:
            create_config_from_example(self._config_path)
            self._read_local_state(clear_sessions=True)
        except (OSError, ConfigError, ValueError, TypeError, AttributeError):
            self._state["error"] = "无法读取配置，请在「诊断与日志」中检查。"

    def state(self) -> dict[str, Any]:
        with self._state_lock:
            return self._state | {
                "providers": {key: value.copy() for key, value in self._state["providers"].items()},
                "logs": list(self._logs),
            }

    def _update(self, **fields: Any) -> None:
        with self._state_lock:
            self._state.update(fields)

    def _add_log(self, message: str, code: str | None = None) -> None:
        time_label = datetime.now().strftime("%H:%M:%S")
        suffix = f" [{code}]" if code else ""
        with self._state_lock:
            self._logs.append(f"{time_label}  {message}{suffix}")

    def _start_watchdog(self) -> None:
        with self._state_lock:
            if self._service is None or self._watchdog is not None or self._closed.is_set():
                return
            self._watchdog = threading.Thread(
                target=self._watchdog_loop, name="szu-desktop-watchdog", daemon=True
            )
            self._watchdog.start()

    def close(self) -> None:
        with self._state_lock:
            if self._closed.is_set():
                return
            self._closed.set()
            watchdog = self._watchdog
        if self._service is not None:
            self._service.cancel_pending_operations()
        if watchdog is not None:
            watchdog.join(timeout=1.0)

    def request(self, command: str, args: dict[str, Any]) -> dict[str, Any]:
        if self._closed.is_set():
            return action_result(False, "窗口正在关闭。", "OPERATION_CANCELLED")
        if not _validate_request(command, args):
            return action_result(False, "操作参数无效。", "INVALID_REQUEST")
        if command == "state":
            self._start_watchdog()
            return self.state()
        if not self._operation.acquire(blocking=False):
            return action_result(False, AUTH_MESSAGES["OPERATION_IN_PROGRESS"], "OPERATION_IN_PROGRESS")
        self._update(busy=command != "refresh")
        try:
            if self._closed.is_set():
                return action_result(False, "窗口正在关闭。", "OPERATION_CANCELLED")
            if self._service is None:
                result = self._simulate(command, args)
            else:
                result = self._execute(command, args)
            if command != "refresh" or not result["success"]:
                self._add_log(result["message"], result["code"])
            return result
        except ConfigError:
            return self._failed(command, "配置无效，请检查配置文件。", "CFG_INVALID")
        except Exception as exc:
            # Request arguments may contain a password, and exception text
            # from providers or editors is not safe for the renderer or logs.
            get_logger().warning("Windows operation %s failed (%s)", command, type(exc).__name__)
            return self._failed(command, "操作未完成，请查看诊断与日志。", "INTERNAL_ERROR")
        finally:
            self._update(busy=False)
            self._operation.release()

    def _failed(self, command: str, message: str, code: str) -> dict[str, Any]:
        self._add_log(f"{ACTION_LABELS[command]}失败。", code)
        return action_result(False, message, code)

    def _read_local_state(self, *, clear_sessions: bool = False) -> None:
        config = _parse_yaml(self._config_path.read_text(encoding="utf-8"))
        fields: dict[str, Any] = {
            "paused": is_paused(),
            "pauseDescription": describe_pause_state(),
            "startupEnabled": is_windows_startup_enabled(),
        }
        if clear_sessions:
            providers = {provider: provider_configuration(config, provider) for provider in PROVIDERS}
            fields.update(
                providers={
                    provider: _provider_state(settings["enabled"], _masked_account(settings["account_label"]))
                    for provider, settings in providers.items()
                },
                networkContext="unknown", updatedAt="", error=None,
            )
        self._update(**fields)

    def _watchdog_loop(self) -> None:
        while not self._closed.wait(WATCHDOG_INTERVAL_SECONDS):
            self._watchdog_tick()

    def _watchdog_tick(self) -> None:
        if self._closed.is_set():
            return
        if not self._operation.acquire(blocking=False):
            # A long manual operation is not a resume from sleep.
            self._last_tick = self._clock()
            return
        try:
            if self._closed.is_set():
                return
            settling = self._network_settling()
            if self._clock() >= self._next_refresh:
                refreshed = self._refresh()
                if not refreshed["success"] and not self._closed.is_set():
                    self._add_log(refreshed["message"], refreshed["code"])
            if settling or self._closed.is_set() or not self._status or is_paused():
                return
            if should_start_auto_login(self._status) and self._schedule.consume_if_due():
                self._recover_automatically()
        except Exception as exc:
            get_logger().warning("Windows watchdog failed (%s)", type(exc).__name__)
            self._add_log("后台检查失败，将自动重试。", "INTERNAL_ERROR")
            self._schedule_retry()
        finally:
            self._last_tick = self._clock()
            self._operation.release()

    def _network_settling(self) -> bool:
        """Track route changes and resumes. Return True while recovery must wait."""
        assert self._service is not None
        now = self._clock()
        route = self._route_source()
        changed = self._last_route is not None and route != self._last_route
        resumed = now - self._last_tick > RESUME_GAP_SECONDS
        self._last_route = route
        if changed:
            self._service.network_changed()
            self._next_refresh = now
        if not route:
            self._settle_until = None
        elif self._settle_until is None and (changed or resumed):
            # Later changes keep this deadline, so a burst cannot postpone recovery.
            self._settle_until = now + NETWORK_SETTLE_SECONDS
            get_logger().info(
                "automatic_recovery settling trigger=%s", "network-change" if changed else "wake"
            )
        if self._settle_until is None:
            return False
        if now < self._settle_until:
            return True
        self._settle_until = None
        self._next_refresh = now
        self._schedule.allow_immediate_attempt()
        return False

    def _schedule_retry(self) -> None:
        self._next_refresh = self._clock() + STATUS_REFRESH_SECONDS

    def _refresh(self) -> dict[str, Any]:
        assert self._service is not None
        self._update(refreshing=True)
        try:
            status = self._service.status()
            if self._closed.is_set():
                return action_result(False, "窗口正在关闭。", "OPERATION_CANCELLED")
            code = next(
                (item.get("errorCode") for item in status["providers"].values()
                 if item.get("errorCode") in {"OPERATION_IN_PROGRESS", "ENV_NETWORK_CHANGED", "OPERATION_CANCELLED", "INTERNAL_ERROR"}),
                None,
            )
            if code is not None:
                self._status = None
                self._update(error=AUTH_MESSAGES.get(code, "网络发生变化，等待刷新。"))
                return action_result(False, "状态尚未更新，将自动重试。", code)

            self._status = status
            self._observe_transition(status)
            providers = {
                provider: self._provider_snapshot(status["providers"][provider])
                for provider in PROVIDERS
            }
            network = status["networkContext"]
            self._update(
                providers=providers, networkContext=network if network in NETWORK_CONTEXTS else "unknown",
                error=None, updatedAt=datetime.now().isoformat(timespec="seconds"),
                paused=bool(status["paused"]), pauseDescription=str(status.get("pauseDescription", "")),
                startupEnabled=is_windows_startup_enabled(),
            )
            return action_result(True, "状态已更新。")
        except ConfigError:
            self._status = None
            self._update(error="请检查配置文件，并设置校园网账号。")
            return action_result(False, "配置还未就绪。", "CFG_INVALID")
        except Exception as exc:
            self._status = None
            get_logger().warning("Windows status refresh failed (%s)", type(exc).__name__)
            self._update(error="状态刷新失败，将自动重试。")
            return action_result(False, "状态刷新失败，将自动重试。", "INTERNAL_ERROR")
        finally:
            self._schedule_retry()
            self._update(refreshing=False)

    @staticmethod
    def _provider_snapshot(item: dict[str, Any]) -> dict[str, Any]:
        enabled = bool(item["enabled"])
        state = item["state"] if item["state"] in SESSION_STATES else "unknown"
        if state == "online" and item.get("accountMatch") is not True:
            state = "otherSession" if item.get("accountMatch") is False else "unknown"
        account = str(item.get("account") or "").partition("@")[0]
        shown_account = account if account.isprintable() and MASKED_ACCOUNT.fullmatch(account) else "未设置"
        return {
            "enabled": enabled,
            "state": state if enabled else "disabled",
            "account": shown_account,
            "onlineDeviceCount": _optional_count(item.get("onlineDeviceCount")),
            "onlineDeviceLimit": _optional_count(item.get("onlineDeviceLimit")),
        }

    def _observe_transition(self, status: dict[str, Any]) -> None:
        provider = status.get("autoLoginProvider")
        offline = (
            provider in PROVIDERS and status["providers"][provider]["state"] == "offline"
            and status["networkContext"] == provider
        )
        transition = provider if offline else None
        if transition is not None and transition != self._last_transition:
            self._schedule.allow_immediate_attempt()
        self._last_transition = transition

    def _recover_automatically(self) -> None:
        assert self._service is not None
        result = auth_result(self._service.recover_automatically(), "后台自动检查")
        if self._closed.is_set():
            return
        if result["success"]:
            self._schedule.record_success()
            self._last_recovery_code = None
        else:
            self._schedule.record_failure()
            code = result["code"] or "INTERNAL_ERROR"
            if code != self._last_recovery_code:
                seconds = self._schedule.current_interval_seconds
                self._add_log(f"后台自动检查未完成，每 {seconds} 秒检查一次。", result["code"])
            self._last_recovery_code = code
        self._next_refresh = self._clock()

    def _execute(self, command: str, args: dict[str, Any]) -> dict[str, Any]:
        assert self._service is not None
        if command == "refresh":
            return self._refresh()
        if command == "login":
            result = self._service.login("auto", manual=True)
        elif command == "logout":
            self._service.pause()
            if not is_paused():
                return action_result(False, "自动恢复未暂停，退出操作已停止。", "PAUSE_FAILED")
            self._update(paused=True, pauseDescription=describe_pause_state())
            if self._closed.is_set():
                return action_result(False, "窗口正在关闭。", "OPERATION_CANCELLED")
            result = self._service.logout("auto")
        else:
            return self._settings_action(command, args)
        self._next_refresh = self._clock()
        return auth_result(result, ACTION_LABELS[command])

    def _settings_action(self, command: str, args: dict[str, Any]) -> dict[str, Any]:
        assert self._service is not None
        match command:
            case "pause" | "resume" | "resetPause":
                pausing = command == "pause"
                if pausing:
                    self._service.pause()
                else:
                    self._service.resume()
                if is_paused() != pausing:
                    return action_result(False, "暂停状态未能更新。", "PAUSE_FAILED")
                if not pausing:
                    self._schedule.allow_immediate_attempt()
                    self._next_refresh = self._clock()
                self._read_local_state()
            case "setProvider" | "setAccount":
                if command == "setProvider":
                    set_provider_enabled(args["provider"], args["enabled"], path=self._config_path)
                else:
                    set_provider_account(args["provider"], args["account"], path=self._config_path)
                self._service.clear_provider_state(args["provider"])
                self._service.network_changed()
                self._status = None
                self._next_refresh = self._clock()
                self._read_local_state(clear_sessions=True)
            case "setPassword":
                if not self.state()["credentialAvailable"]:
                    return action_result(False, "Windows 凭据管理器不可用。", "CRED_STORE_FAILURE")
                config = load_config(self._config_path)
                identity = provider_configuration(config, args["provider"])["account_label"]
                if not identity or identity == USERNAME_PLACEHOLDER:
                    return action_result(False, "请先设置校园网账号。", "CFG_INVALID")
                set_provider_password(config, args["provider"], args["password"])
                self._service.clear_provider_state(args["provider"])
                self._service.network_changed()
                self._next_refresh = self._clock()
                return action_result(True, "密码已保存到 Windows 凭据管理器。")
            case "setStartup":
                enabled = set_windows_startup_enabled(args["enabled"])
                self._update(startupEnabled=enabled)
            case "openConfig":
                create_config_from_example(self._config_path)
                open_path_with_default_app(self._config_path)
            case "openLog":
                if not LOG_FILE.is_file():
                    return action_result(False, "还没有可打开的日志。", "LOG_MISSING")
                open_path_with_default_app(LOG_FILE)
            case "report":
                report = create_diagnostic_report(self.state()["version"])
                open_path_with_default_app(report)
            case _:
                return action_result(False, "操作参数无效。", "INVALID_REQUEST")
        return action_result(True, f"{ACTION_LABELS[command]}完成。")

    def _simulate(self, command: str, args: dict[str, Any]) -> dict[str, Any]:
        state = self.state()
        if command in {"logout", "pause", "resume", "resetPause"}:
            paused = command in {"logout", "pause"}
            self._update(paused=paused, pauseDescription="手动暂停" if paused else "")
        if command == "setStartup":
            self._update(startupEnabled=args["enabled"])
        if command == "setProvider":
            providers = state["providers"]
            providers[args["provider"]] = _provider_state(
                args["enabled"], providers[args["provider"]]["account"]
            )
            self._update(providers=providers)
        if command == "setAccount":
            providers = state["providers"]
            providers[args["provider"]]["account"] = _masked_account(args["account"].strip())
            self._update(providers=providers)
        return action_result(True, f"离线演示 · {ACTION_LABELS[command]}。")
