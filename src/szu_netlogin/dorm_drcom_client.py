"""Dorm-area Dr.COM / ePortal login client for Shenzhen University."""

from __future__ import annotations

import random
import re
import socket
import time
from dataclasses import asdict, dataclass
from ipaddress import IPv4Address, AddressValueError
from typing import Any, Literal
from urllib.parse import urlparse

import requests

from .config import ConfigError, normalize_gateway_host, validate_portal_endpoint
from .logger import get_logger, redact_sensitive_text
from .portal_detect import SourceAddressAdapter, is_campus_source_ip
from .rust_core import call

LoginStatus = Literal["success", "failed", "unknown"]
LogoutStatus = Literal["success", "failed", "unknown"]
PortalSessionState = Literal["online", "offline", "unknown"]
USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0 Safari/537.36"
)
DORM_ONLINE_DEVICE_LIMIT = 3


def _dorm(operation: str, **args: Any) -> dict[str, Any]:
    return call(f"dorm.{operation}", args)


@dataclass(frozen=True)
class LoginResult:
    status: LoginStatus
    reason: str = ""
    http_status: int = 0
    source_ip: str = ""

    @property
    def ok(self) -> bool:
        return self.status == "success"


@dataclass(frozen=True)
class LogoutResult:
    status: LogoutStatus
    reason: str = ""


@dataclass(frozen=True)
class PortalTerminalParams:
    ip: str = ""
    mac: str = "000000000000"
    vlan: str = "0"
    wlan_ac_ip: str = ""
    wlan_ac_name: str = ""
    js_version: str = "4.1.3"
    page_url: str = ""


@dataclass(frozen=True)
class PortalStatusResult:
    readable: bool = False
    declared_online: bool | None = None
    account: str = ""
    ip: str = ""
    mac: str = ""
    vlan: str = "0"
    wlan_ac_ip: str = ""
    wlan_ac_name: str = ""


@dataclass(frozen=True)
class PortalOnlineListResult:
    readable: bool = False
    exact_record: dict[str, Any] | None = None
    exact_record_present: bool | None = None
    # Raw records are retained only inside the client for logout compatibility;
    # callers receive the aggregate count below and never device identities.
    account_records: tuple[dict[str, Any], ...] = ()
    device_count: int | None = None
    count_reliable: bool = False


@dataclass(frozen=True)
class PortalSessionFact:
    state: PortalSessionState = "unknown"
    account: str = ""
    ip: str = ""
    mac: str = ""
    vlan: str = "0"
    wlan_ac_ip: str = ""
    wlan_ac_name: str = ""
    status_was_readable: bool = False
    online_list_was_readable: bool = False
    exact_online_record_present: bool | None = None
    online_device_count: int | None = None
    online_device_limit: int = DORM_ONLINE_DEVICE_LIMIT
    account_prefix: str = ""

    def matches(self, username: str, source_ip: str) -> bool:
        return bool(_dorm("matches", fact=asdict(self), username=username,
                          source_ip=source_ip, prefix=self.account_prefix)["value"])


class DormDrcomClient:
    """Client for the dorm Dr.COM login GET endpoint."""

    def __init__(self, config: dict[str, Any]) -> None:
        self.config = config
        self.auth = config["auth"]
        self.session = requests.Session()
        self.session.trust_env = False
        self.logger = get_logger()

    def build_login_params(
        self, username: str, password: str, source_ip: str = "", *, nonce: str = ""
    ) -> dict[str, str]:
        return _dorm(
            "login_params",
            callback=str(self.auth["callback"]),
            login_method=str(self.auth["login_method"]),
            prefix=str(self.auth["account_prefix"]),
            username=username,
            password=password,
            source_ip=source_ip,
            js_version=str(self.auth.get("logout_js_version") or self.auth.get("js_version") or "4.1.3"),
            v=nonce,
        )

    def build_unbind_params(
        self, username: str, terminal: PortalTerminalParams | None = None,
        server_mac: str = "", *, nonce: str = "",
    ) -> dict[str, str]:
        terminal = terminal or self.discover_logout_terminal_params(username)
        return _dorm(
            "unbind_params", callback=self.auth.get("unbind_callback") or self.auth.get("callback"),
            account=username, terminal=asdict(terminal), server_mac=server_mac,
            v=nonce, lang="zh" if nonce else "",
        )

    def build_logout_params(
        self, username: str, terminal: PortalTerminalParams | None = None, *, nonce: str = "",
    ) -> dict[str, str]:
        terminal = terminal or self.discover_logout_terminal_params(username)
        return _dorm(
            "logout_params", callback=self.auth.get("logout_callback"),
            login_method=self.auth["login_method"], wire_account=self.auth.get("logout_user_account"),
            wire_password=self.auth.get("logout_user_password"), ac_logout=self.auth.get("logout_ac_logout"),
            register_mode=self.auth.get("logout_register_mode"), terminal=asdict(terminal),
            v=nonce, lang="zh" if nonce else "",
        )

    def login(self, username: str, password: str) -> bool | None:
        result = self.login_with_result(username, password)
        if result.status == "success":
            return True
        if result.status == "failed":
            return False
        return None

    def login_with_result(
        self, username: str, password: str, known_source_ip: str = "",
    ) -> LoginResult:
        timeout_seconds = int(self.auth["timeout_seconds"])
        login_url = self._safe_portal_url(str(self.auth.get("login_url") or ""), "login_url")
        if not login_url:
            return LoginResult("failed", "portal_url_invalid")
        source_ip = _normalize_ip(known_source_ip or _get_source_ip(login_url, timeout_seconds))
        if not is_campus_source_ip(self.config, source_ip):
            self.logger.warning("宿舍区 Dr.COM 登录停止：源 IP 未通过校园网段校验")
            return LoginResult("failed", "source_ip_unverified", source_ip=source_ip)
        self._bind_source(source_ip)

        # A timeout or 5xx can hide an accepted login. Re-read the portal session
        # before reporting a failure, as the macOS client does.
        arguments: dict[str, Any] = {"recover_ambiguous": True}
        try:
            response = self.session.get(
                login_url,
                params=self.build_login_params(
                    username, password, source_ip, nonce=str(random.randint(500, 10499))
                ),
                timeout=timeout_seconds, allow_redirects=False,
                headers=self._portal_headers(login_url),
            )
            arguments.update(http_status=response.status_code, text=response.text)
        except requests.RequestException as exc:
            self.logger.error("宿舍区 Dr.COM 登录请求失败 type=%s", type(exc).__name__)
            arguments["transport_error"] = _login_request_exception_reason(exc)
        result = _dorm("login_step", **arguments)
        if result.get("fetch_err_code"):
            err_url = self._safe_portal_url(self._endpoint("err_code"), "err_code_url")
            err_text = ""
            if err_url:
                try:
                    err_params = _dorm(
                        "err_code_params",
                        callback="dr1005",
                        ip=source_ip,
                        mac="000000000000",
                        js_version=str(self.auth.get("logout_js_version") or "4.1.3"),
                        v=str(random.randint(500, 10499)),
                    )
                    err_response = self.session.get(
                        err_url, params=err_params, timeout=min(timeout_seconds, 4),
                        allow_redirects=False, headers=self._portal_headers(login_url),
                    )
                    if 200 <= err_response.status_code < 300:
                        err_text = err_response.text
                except requests.RequestException:
                    err_text = ""
            arguments["err_code_text"] = err_text
            result = _dorm("login_step", **arguments)
        if result["verify"]:
            if result.get("service_unavailable"):
                arguments["verification"] = self.verify_login(
                    username, source_ip, service_unavailable=True
                )
            else:
                arguments["verification"] = self.verify_login(username, source_ip)
            result = _dorm("login_step", **arguments)
        return LoginResult(result["status"], result["reason"], arguments.get("http_status", 0), source_ip)

    def _bind_source(self, source_ip: str) -> None:
        adapter = SourceAddressAdapter(source_ip)
        self.session.mount("http://", adapter)
        self.session.mount("https://", adapter)

    def verify_login(
        self, username: str, source_ip: str, *, service_unavailable: bool = False,
    ) -> bool | None:
        return self._verify(
            username, source_ip, logout=False, service_unavailable=service_unavailable
        )["confirmed"]

    def _verify(
        self,
        username: str,
        source_ip: str,
        *,
        logout: bool,
        service_unavailable: bool = False,
    ) -> dict[str, Any]:
        observations: list[str] = []
        while True:
            step = _dorm(
                "verify_step",
                observations=observations,
                logout=logout,
                service_unavailable=service_unavailable,
            )
            if step["delay_ms"] is None:
                return step
            if step["delay_ms"]:
                time.sleep(step["delay_ms"] / 1000)
            fact = self.session_fact(username, source_ip)
            observation = "matches" if not logout and fact.matches(username, source_ip) else fact.state
            observations.append(observation)

    def session_fact(self, username: str, source_ip: str) -> PortalSessionFact:
        source_ip = _normalize_ip(source_ip)
        if not source_ip:
            return PortalSessionFact()
        self._bind_source(source_ip)
        status = asdict(self._fetch_portal_status())
        prefix = str(self.auth.get("account_prefix") or "").strip()
        args = {"username": username, "source_ip": source_ip, "prefix": prefix, "status": status}
        query = _dorm("session_query", **args)
        online = self._fetch_online_list(query["username"], query["source_ip"], account_prefix=prefix)
        return PortalSessionFact(**_dorm("session_fact", online_list=asdict(online), **args))

    def logout(self, username: str, known_source_ip: str = "") -> LogoutResult:
        logout_url = self._get_logout_url()
        if not logout_url:
            configured = str(self.auth.get("logout_url") or "").strip()
            return LogoutResult("failed", "logout_url_invalid" if configured else "logout_url_not_configured")

        timeout = int(self.auth["timeout_seconds"])
        source_ip = _normalize_ip(known_source_ip or _get_source_ip(logout_url, timeout))
        if not is_campus_source_ip(self.config, source_ip):
            self.logger.warning("宿舍区 Dr.COM 退出停止：源 IP 未通过校园网段校验")
            return LogoutResult("failed", "source_ip_unverified")
        self._bind_source(source_ip)
        before = self.session_fact(username, source_ip)
        start = _dorm("logout_start", state=before.state, session_matches=before.matches(username, source_ip))
        if start["status"] != "continue":
            return LogoutResult(**start)

        terminal = self.discover_logout_terminal_params(username, source_ip=source_ip, session_fact=before)
        if not terminal.ip:
            return LogoutResult("failed", "terminal_ip_not_found")
        plan = _dorm(
            "logout_plan", portal_url=logout_url, unbind_url=self._get_unbind_url(logout_url),
            session_mac=before.mac, legacy_unbind=True,
        )
        last: dict[str, Any] = {}
        for step in plan["steps"]:
            endpoint = step["url"]
            if step["type"] == "unbind":
                unbind = self.build_unbind_params(before.account or username, terminal, server_mac=before.mac)
                accepted = self._request_logout_unbind(endpoint, unbind, timeout)
                if accepted is True:
                    state = self._verified_session_state(username, source_ip)
                    decision = _dorm("logout_result", step=step["type"], state=state, accepted=accepted)
                    if decision["status"] == "success":
                        return LogoutResult(**decision)
                continue

            params = self.build_logout_params(username, terminal)
            try:
                response = self.session.get(
                    endpoint, params=params, timeout=timeout, allow_redirects=False,
                    headers=self._portal_headers(terminal.page_url),
                )
                outcome = (_dorm("classify", value=self.parse_jsonp_response(response.text))
                           if 200 <= response.status_code < 300 else {})
            except requests.RequestException as exc:
                self.logger.error("宿舍区 Dr.COM 退出请求失败 type=%s", type(exc).__name__)
                outcome = {"transport_error": True}
            state = self._verified_session_state(username, source_ip)
            last = _dorm("logout_result", step=step["type"], state=state, **outcome)
            if last["status"] == "success":
                return LogoutResult(**last)
        return LogoutResult(**last) if last else LogoutResult("unknown", "session_verification_unavailable")

    def _verified_session_state(self, username: str, source_ip: str) -> PortalSessionState:
        return self._verify(username, source_ip, logout=True)["state"]

    def discover_logout_terminal_params(
        self,
        username: str,
        source_ip: str = "",
        session_fact: PortalSessionFact | None = None,
    ) -> PortalTerminalParams:
        page_url = self._get_logout_page_url()
        page_text = self._fetch_logout_page(page_url)
        if session_fact is None:
            online_record = self._fetch_online_record(username, source_ip)
        else:
            online_record = {
                "user_account": session_fact.account,
                "online_ip": session_fact.ip,
                "online_mac": session_fact.mac,
            }

        return _build_portal_terminal_params(
            page_url=page_url,
            page_text=page_text,
            online_record=online_record,
            source_ip=source_ip,
            js_version=str(self.auth.get("logout_js_version") or self.auth.get("js_version") or "4.1.3"),
        )

    def _safe_portal_url(self, value: str, field_name: str) -> str:
        try:
            expected_origin = None
            if field_name != "login_url":
                login = validate_portal_endpoint(
                    self.config,
                    str(self.auth.get("login_url") or ""),
                    "login_url",
                )
                expected_origin = (
                    login.scheme.lower(),
                    normalize_gateway_host(login.hostname or ""),
                    login.port or 0,
                )
            validate_portal_endpoint(
                self.config,
                value,
                field_name,
                expected_origin=expected_origin,
            )
        except ConfigError:
            self.logger.warning("宿舍区 Dr.COM %s 配置不安全，拒绝请求", field_name)
            return ""
        return value.strip()

    def _get_logout_url(self) -> str:
        configured = str(self.auth.get("logout_url") or "").strip()
        url = configured or self._endpoint("configured", kind="logout")
        return self._safe_portal_url(url, "logout_url") if url else ""

    def _get_unbind_url(self, logout_url: str) -> str:
        configured = str(self.auth.get("unbind_url") or "").strip()
        url = configured or self._endpoint("unbind", wire_logout_url=logout_url)
        return self._safe_portal_url(url, "unbind_url") if url else ""

    def _get_logout_page_url(self) -> str:
        configured = str(self.auth.get("logout_page_url") or "").strip()
        url = configured or self._endpoint("page")
        return self._safe_portal_url(url, "logout_page_url") if url else ""

    def _fetch_logout_page(self, page_url: str) -> str:
        if not page_url:
            return ""

        try:
            response = self.session.get(
                page_url,
                timeout=int(self.auth["timeout_seconds"]),
                allow_redirects=False,
                headers=self._portal_headers(page_url),
            )
        except requests.RequestException as exc:
            self.logger.info(
                "宿舍区 Dr.COM 退出页参数获取失败：type=%s reason=%s",
                type(exc).__name__,
                _safe_exception_summary(exc),
            )
            return ""

        if not 200 <= response.status_code < 300:
            self.logger.info("宿舍区 Dr.COM 退出页参数获取失败：HTTP 状态码=%s", response.status_code)
            return ""

        return response.text

    def _fetch_portal_status(self) -> PortalStatusResult:
        status_url = self._get_status_url()
        if not status_url:
            return PortalStatusResult()

        try:
            response = self.session.get(
                status_url,
                params={"callback": "dr1002"},
                timeout=int(self.auth["timeout_seconds"]),
                allow_redirects=False,
                headers=self._portal_headers(),
            )
        except requests.RequestException as exc:
            self.logger.info(
                "宿舍区 Dr.COM 会话状态获取失败：type=%s reason=%s",
                type(exc).__name__,
                _safe_exception_summary(exc),
            )
            return PortalStatusResult()

        if not 200 <= response.status_code < 300:
            self.logger.info("宿舍区 Dr.COM 会话状态获取失败：HTTP 状态码=%s", response.status_code)
            return PortalStatusResult()

        parsed = self.parse_jsonp_response(response.text)
        return PortalStatusResult(**_dorm("status", value=parsed))

    def _fetch_online_list(
        self,
        expected_account: str,
        expected_ip: str,
        *,
        account_prefix: str = "",
    ) -> PortalOnlineListResult:
        portal_api = self._get_portal_api_url()
        if not portal_api:
            return PortalOnlineListResult()

        try:
            response = self.session.get(
                f"{portal_api}online_list",
                params={"callback": "dr9999"},
                timeout=int(self.auth["timeout_seconds"]),
                allow_redirects=False,
                headers=self._portal_headers(self._get_logout_page_url()),
            )
        except requests.RequestException as exc:
            self.logger.info(
                "宿舍区 Dr.COM 在线列表获取失败：type=%s reason=%s",
                type(exc).__name__,
                _safe_exception_summary(exc),
            )
            return PortalOnlineListResult()

        if not 200 <= response.status_code < 300:
            self.logger.info("宿舍区 Dr.COM 在线列表获取失败：HTTP 状态码=%s", response.status_code)
            return PortalOnlineListResult()

        parsed = self.parse_jsonp_response(response.text)
        result = _dorm(
            "online_list", records=parsed.get("list") if isinstance(parsed, dict) else None,
            username=expected_account, source_ip=expected_ip, prefix=account_prefix,
        )
        result["account_records"] = tuple(result["account_records"])
        return PortalOnlineListResult(**result)

    def _fetch_online_record(self, username: str, source_ip: str = "") -> dict[str, Any]:
        """Compatibility wrapper that only returns an exact account/IP record."""
        return self._fetch_online_list(
            username,
            _normalize_ip(source_ip),
            account_prefix=str(self.auth.get("account_prefix") or "").strip(),
        ).exact_record or {}

    def _get_portal_api_url(self) -> str:
        url = self._endpoint("api")
        return self._safe_portal_url(url, "portal_api_url") if url else ""

    def _get_status_url(self) -> str:
        if not self._get_logout_page_url():
            return ""
        url = self._endpoint("status")
        return self._safe_portal_url(url, "status_url") if url else ""

    def _portal_headers(self, page_url: str = "") -> dict[str, str]:
        referer = self._endpoint("referer", configured_url=page_url)
        return {"User-Agent": USER_AGENT, "Referer": referer or "http://172.30.255.42/"}

    def _endpoint(self, role: str, **args: Any) -> str:
        result = _dorm(
            "endpoint", role=role, login_url=self.auth.get("login_url"),
            page_url=self.auth.get("logout_page_url"), **args,
        )
        return result["url"] or ""

    def _request_logout_unbind(
        self,
        unbind_url: str,
        params: dict[str, str],
        timeout_seconds: int,
    ) -> bool | None:
        if not unbind_url:
            self.logger.info("宿舍区 Dr.COM MAC 解绑接口无法从 logout_url 推导，跳过 unbind")
            return None

        try:
            response = self.session.get(
                unbind_url,
                params=params,
                timeout=timeout_seconds,
                allow_redirects=False,
                headers=self._portal_headers(),
            )
        except requests.RequestException as exc:
            self.logger.info(
                "宿舍区 Dr.COM MAC 解绑请求异常，继续尝试退出：type=%s reason=%s",
                type(exc).__name__,
                _safe_exception_summary(exc),
            )
            return None

        if not 200 <= response.status_code < 300:
            return None
        return self.is_success_response(self.parse_jsonp_response(response.text))

    def parse_jsonp_response(self, text: str) -> Any:
        return _dorm("parse", text=text)["value"]

    def is_success_response(self, parsed_or_text: Any) -> bool | None:
        return _dorm("classify", value=parsed_or_text)["accepted"]

    def is_inactive_logout_response(self, parsed_or_text: Any) -> bool:
        return _dorm("classify", value=parsed_or_text)["inactive"]


def _build_portal_terminal_params(
    page_url: str, page_text: str, online_record: dict[str, Any],
    source_ip: str, js_version: str,
) -> PortalTerminalParams:
    return PortalTerminalParams(**_dorm(
        "terminal", page_url=page_url, page_text=page_text, online_record=online_record,
        source_ip=source_ip, js_version=js_version,
    ))


def _select_online_record(
    parsed: Any, username: str, source_ip: str, *, account_prefix: str = "",
) -> dict[str, Any]:
    records = parsed.get("list") if isinstance(parsed, dict) else None
    return _dorm(
        "online_list", records=records, username=username, source_ip=source_ip, prefix=account_prefix,
    )["exact_record"] or {}


def _account_online_records(
    records: Any, username: str, *, account_prefix: str = "",
) -> tuple[list[dict[str, Any]], int | None, bool]:
    result = _dorm("online_list", records=records, username=username, prefix=account_prefix)
    return result["account_records"], result["device_count"], result["count_reliable"]


def _ip_to_parse_int(ip: str) -> str:
    return _dorm("portal_integer", value=ip)["value"]


def _normalize_ip(value: str) -> str:
    candidate = value.strip()
    if not candidate:
        return ""
    try:
        return str(IPv4Address(candidate))
    except AddressValueError:
        return ""


def _login_request_exception_reason(exc: requests.RequestException) -> str:
    if isinstance(exc, (requests.Timeout, requests.ConnectionError)):
        return "gateway_unreachable"
    return "request_exception"


def _get_source_ip(url: str, timeout_seconds: int) -> str:
    parsed = urlparse(url)
    host = parsed.hostname
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    if not host:
        return ""

    try:
        with socket.create_connection((host, port), timeout=timeout_seconds) as sock:
            return str(sock.getsockname()[0])
    except OSError:
        return ""


def _safe_exception_summary(exc: requests.RequestException, password: str = "") -> str:
    text = str(exc).replace("\n", " ")[:160]
    text = redact_sensitive_text(text, password)
    text = re.sub(r"(?i)https?://[^\s)]+", "[url_redacted]", text)
    text = re.sub(r"(?i)(cookie\s*[:=]\s*)[^\s;]+", r"\1***", text)
    return text
