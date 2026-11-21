"""Run Rust SRun commands through the host's source-bound HTTPS transport."""

from __future__ import annotations

import itertools
import time
from collections.abc import Callable
from typing import Any

import requests

from ..contracts import (
    AuthOutcome,
    AuthResult,
    CredentialHandle,
    NetworkContext,
    ProviderProbe,
    SessionResult,
    SessionState,
    Support,
)
from ..rust_core import RustCoreError, call
from ..srun_jsonp import response_body_input
from ..srun_portal import (
    SRUN_PORTAL_HOST,
    PortalDiscoveryError,
    RequestsSRunTransport,
    SRunTransport,
    probe_portal,
)


class TeachingSRunProvider:
    provider_id = "teaching"

    def __init__(
        self,
        transport: SRunTransport | None = None,
        *,
        callback_factory: Callable[[], str] | None = None,
        clock_ms: Callable[[], int] | None = None,
        timeout: float = 8,
    ) -> None:
        self.transport = transport or RequestsSRunTransport()
        counter = itertools.count(1)
        self.callback_factory = callback_factory or (lambda: f"_szu_cb_{next(counter):08x}")
        self.clock_ms = clock_ms or (lambda: int(time.time() * 1000))
        self.timeout = timeout
        self._cancelled_generations: set[int] = set()

    def probe_environment(self, context: NetworkContext) -> ProviderProbe:
        try:
            discovery = probe_portal(
                context.portal_url,
                context.portal_html,
                context.source_ip,
                portal_identity_verified=context.portal_identity_verified,
                source_route_bound=context.source_route_bound,
            )
        except PortalDiscoveryError as exc:
            support = Support.AMBIGUOUS if exc.error_code == "SRUN_CONFIG_CONFLICT" else Support.UNSUPPORTED
            return ProviderProbe(self.provider_id, support, error_code=exc.error_code)
        return ProviderProbe(
            self.provider_id,
            Support.VERIFIED,
            source_ip=context.source_ip,
            client_ip=discovery.client_ip,
            acid=discovery.acid,
            portal_host=discovery.portal_host,
            evidence=discovery.evidence,
            data=discovery,
        )

    def session_status(
        self, context: NetworkContext, probe: ProviderProbe, username: str
    ) -> SessionResult:
        try:
            result = self._run("status", context, probe, username)
        except RustCoreError as exc:
            return SessionResult(SessionState.UNKNOWN, error_code=exc.code)
        return SessionResult(
            state=SessionState(result["state"]),
            account_match=result.get("account_match"),
            client_ip=result.get("client_ip", ""),
            product=result.get("product", ""),
            server_code=result.get("server_code", ""),
            error_code=result.get("error_code", ""),
            retryable=result.get("retryable", False),
        )

    def login(
        self,
        context: NetworkContext,
        probe: ProviderProbe,
        username: str,
        credential: CredentialHandle,
    ) -> AuthResult:
        return self._authenticate("login", context, probe, username, credential)

    def logout(self, context: NetworkContext, probe: ProviderProbe, username: str) -> AuthResult:
        return self._authenticate("logout", context, probe, username)

    def cancel_pending_operations(self, generation: int) -> None:
        self._cancelled_generations.add(generation)

    def _authenticate(
        self,
        action: str,
        context: NetworkContext,
        probe: ProviderProbe,
        username: str,
        credential: CredentialHandle | None = None,
    ) -> AuthResult:
        try:
            result = self._run(action, context, probe, username, credential)
        except RustCoreError as exc:
            return AuthResult(AuthOutcome.FAILED, self.provider_id, error_code=exc.code)
        return AuthResult(
            outcome=AuthOutcome(result["outcome"]),
            provider_id=self.provider_id,
            session_state=SessionState(result["state"]),
            client_ip=result.get("client_ip", ""),
            acid=result.get("acid", ""),
            error_code=result.get("error_code", ""),
            server_code=result.get("server_code", ""),
            retryable=result.get("retryable", False),
        )

    def _run(
        self,
        action: str,
        context: NetworkContext,
        probe: ProviderProbe,
        username: str,
        credential: CredentialHandle | None = None,
    ) -> dict[str, Any]:
        arguments = {
            "action": action,
            "portal_url": context.portal_url,
            "allowed_hosts": [SRUN_PORTAL_HOST],
            "verified": probe.support == Support.VERIFIED and probe.portal_host == SRUN_PORTAL_HOST,
            "source_ip": probe.source_ip,
            "client_ip": probe.client_ip,
            "acid": probe.acid,
            "username": username,
        }
        event: dict[str, Any] = {"step": {"phase": "start"}}
        while True:
            event["cancelled"] = context.generation in self._cancelled_generations
            result = call("teaching.flow", {**arguments, **event})
            command = result["command"]
            if command == "finish":
                return result
            event = {"step": result["step"]}
            if command == "prepare":
                event.update(callback=self.callback_factory(), now=str(self.clock_ms()))
                if (
                    result["credential_required"]
                    and credential is not None
                    and context.generation not in self._cancelled_generations
                ):
                    event["credential"] = credential.reveal()
            elif command == "request":
                if context.generation in self._cancelled_generations:
                    continue
                event.update(self._send(result["path"], result["query"], probe.source_ip))
            else:
                raise RustCoreError("INTERNAL_ERROR")

    def _send(self, path: str, query: dict[str, str], source_ip: str) -> dict[str, Any]:
        try:
            response = self.transport.get(path, query, source_ip=source_ip, timeout=self.timeout)
        except requests.exceptions.SSLError:
            return {"transport_error": "NET_TLS_FAILED"}
        except requests.TooManyRedirects:
            return {"transport_error": "NET_PROXY_INTERCEPTED"}
        except requests.exceptions.Timeout:
            return {"transport_error": "NET_TIMEOUT"}
        except requests.exceptions.ConnectionError:
            return {"transport_error": "NET_DNS_FAILED"}
        except requests.RequestException:
            return {"transport_error": "NET_TIMEOUT"}
        return {"status_code": response.status_code, **response_body_input(response.body)}
