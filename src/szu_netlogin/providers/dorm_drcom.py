"""Provider adapter for the shared Dr.COM protocol engine."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import asdict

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
from ..dorm_drcom_client import DormDrcomClient, _dorm


class DormDrcomProvider:
    provider_id = "dorm"

    def __init__(self, config: dict, client_factory: Callable[[dict], DormDrcomClient] = DormDrcomClient) -> None:
        self.config = config
        self.client = client_factory(config)
        self._cancelled_generations: set[int] = set()

    def probe_environment(self, context: NetworkContext) -> ProviderProbe:
        probe = _dorm(
            "probe", identity_verified=context.portal_identity_verified,
            route_bound=context.source_route_bound, source_ip=context.source_ip,
        )
        if probe["error_code"]:
            return ProviderProbe(self.provider_id, Support.UNSUPPORTED, error_code=probe["error_code"])
        return ProviderProbe(
            self.provider_id,
            Support.VERIFIED,
            source_ip=context.source_ip,
            client_ip=context.source_ip,
            portal_host="dorm-gateway",
            evidence=("gateway", "source-route"),
        )

    def session_status(
        self, context: NetworkContext, probe: ProviderProbe, username: str
    ) -> SessionResult:
        if context.generation in self._cancelled_generations:
            return SessionResult(SessionState.BLOCKED, error_code="OPERATION_CANCELLED")
        fact = self.client.session_fact(username, probe.source_ip)
        decision = _dorm(
            "session_result", fact=asdict(fact), username=username,
            source_ip=probe.source_ip, prefix=fact.account_prefix,
        )
        return SessionResult(
            SessionState(decision["state"]),
            account_match=decision["session_matches"] if fact.state == "online" else None,
            exact_online_record_present=decision["exact_online_record_present"],
            account_conflict=decision["account_match"] is False,
            client_ip=decision["client_ip"],
            error_code=decision["error_code"],
            online_device_count=decision["online_device_count"],
            online_device_limit=decision["online_device_limit"],
        )

    def login(
        self,
        context: NetworkContext,
        probe: ProviderProbe,
        username: str,
        credential: CredentialHandle,
    ) -> AuthResult:
        if context.generation in self._cancelled_generations:
            return AuthResult(AuthOutcome.CANCELLED, self.provider_id, error_code="OPERATION_CANCELLED")
        result = self.client.login_with_result(
            username,
            credential.reveal(),
            known_source_ip=probe.source_ip,
        )
        source_ip = result.source_ip or probe.source_ip
        args = {"status": result.status, "reason": result.reason}
        decision = _dorm("provider_result", **args)
        if decision["verify"]:
            fact = self.client.session_fact(username, source_ip)
            confirmation = _dorm(
                "session_result", fact=asdict(fact), username=username,
                source_ip=source_ip, prefix=fact.account_prefix,
            )
            decision = _dorm("provider_result", **args, confirmation=confirmation)
        if context.generation in self._cancelled_generations:
            return AuthResult(AuthOutcome.CANCELLED, self.provider_id, error_code="OPERATION_CANCELLED")
        return self._auth_result(decision, source_ip)

    def logout(self, context: NetworkContext, probe: ProviderProbe, username: str) -> AuthResult:
        if context.generation in self._cancelled_generations:
            return AuthResult(AuthOutcome.CANCELLED, self.provider_id, error_code="OPERATION_CANCELLED")
        result = self.client.logout(username, known_source_ip=probe.source_ip)
        decision = _dorm("provider_result", status=result.status, reason=result.reason, logout=True)
        return self._auth_result(decision, probe.source_ip)

    def cancel_pending_operations(self, generation: int) -> None:
        self._cancelled_generations.add(generation)

    def _auth_result(self, decision: dict, source_ip: str) -> AuthResult:
        return AuthResult(
            AuthOutcome(decision["outcome"]),
            self.provider_id,
            session_state=SessionState(decision["session_state"]),
            client_ip=source_ip,
            account_match=decision["account_match"],
            error_code=decision["error_code"],
            retryable=decision["retryable"],
            online_device_count=decision["online_device_count"],
            online_device_limit=decision["online_device_limit"],
        )
