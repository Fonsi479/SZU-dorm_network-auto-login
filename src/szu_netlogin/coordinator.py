"""Run the Rust coordinator using Python transports and system credentials."""

from __future__ import annotations

import threading
import time
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from typing import Any

from .contracts import (
    AuthOutcome,
    AuthResult,
    CredentialLoader,
    NetworkAuthProvider,
    NetworkContext,
    ProviderProbe,
    SessionResult,
    SessionState,
    Support,
)
from .rust_core import RustCoreError, call


@dataclass
class CoordinatorSettings:
    dorm_enabled: bool = True
    teaching_enabled: bool = False
    automatic_enabled: bool = True
    paused: bool = False


@dataclass(frozen=True)
class CoordinatorProviderStatus:
    enabled: bool
    session: SessionResult


@dataclass(frozen=True)
class CoordinatorStatus:
    network_context: str
    providers: Mapping[str, CoordinatorProviderStatus]
    generation: int
    auto_login_provider: str | None = None
    error_code: str = ""


Context = NetworkContext | Mapping[str, NetworkContext]
Usernames = str | Mapping[str, str]
CredentialLoaders = CredentialLoader | Mapping[str, CredentialLoader]


class CampusNetworkCoordinator:
    def __init__(
        self,
        providers: Iterable[NetworkAuthProvider],
        *,
        settings: CoordinatorSettings | None = None,
        clock: Callable[[], float] = time.monotonic,
        jitter: Callable[[], float] = lambda: 0.0,
    ) -> None:
        self.providers = {provider.provider_id: provider for provider in providers}
        self.settings = settings or CoordinatorSettings()
        self.clock = clock
        self.jitter = jitter
        self._generation = 0
        self._machine: dict[str, Any] | None = None
        self._lock = threading.Lock()
        self._generation_lock = threading.RLock()

    @property
    def generation(self) -> int:
        with self._generation_lock:
            return self._generation

    @generation.setter
    def generation(self, new_generation: int) -> None:
        with self._generation_lock:
            self._generation = new_generation

    def advance_generation(self) -> int:
        with self._generation_lock:
            old_generation = self.generation
            new_generation = old_generation + 1
            self.generation = new_generation
            providers = tuple(self.providers.values())
        for provider in providers:
            provider.cancel_pending_operations(old_generation)
        return new_generation

    def update_runtime(
        self,
        providers: Iterable[NetworkAuthProvider],
        settings: CoordinatorSettings,
    ) -> None:
        with self._generation_lock:
            self.providers = {provider.provider_id: provider for provider in providers}
            self.settings = settings

    def clear_provider_state(self, provider_id: str | None = None) -> None:
        with self._generation_lock:
            if self._machine is None:
                return
            payload: dict[str, Any] = {"machine": self._machine}
            if provider_id is not None:
                payload["provider"] = provider_id
            try:
                reply = call("coordinator.clear_safety_state", payload)
                if isinstance(reply.get("machine"), dict):
                    self._machine = reply["machine"]
            except RustCoreError:
                pass

    def login(
        self,
        context: Context,
        username: Usernames,
        credential_loader: CredentialLoaders,
        *,
        requested_provider: str = "auto",
        manual: bool = False,
        force: bool = False,
    ) -> AuthResult:
        return self._authenticate(
            context,
            username,
            credential_loader,
            operation="force" if force else "login",
            requested_provider=requested_provider,
            automatic=not manual,
        )

    def force_login(
        self,
        context: Context,
        username: Usernames,
        credential_loader: CredentialLoaders,
        *,
        requested_provider: str = "dorm",
    ) -> AuthResult:
        return self.login(
            context, username, credential_loader,
            requested_provider=requested_provider, manual=True, force=True,
        )

    def recover_stale_dorm_session(
        self,
        context: Context,
        username: Usernames,
        credential_loader: CredentialLoaders,
    ) -> AuthResult:
        return self._authenticate(
            context,
            username,
            credential_loader,
            operation="recover",
            requested_provider="dorm",
            automatic=True,
        )

    def _authenticate(
        self,
        context: Context,
        usernames: Usernames,
        credential_loaders: CredentialLoaders,
        *,
        operation: str,
        requested_provider: str,
        automatic: bool,
    ) -> AuthResult:
        if not self._lock.acquire(blocking=False):
            return self._blocked(requested_provider, "OPERATION_IN_PROGRESS")
        try:
            common = {
                "generation": self._context_generation(context),
                "operation": operation,
                "requested": self._requested(requested_provider),
                "automatic": automatic,
            }
            providers = self.providers
            decision, probes = self._select(context, providers, common)
            provider_id = decision.get("provider") or requested_provider
            if decision["action"] != "session":
                return self._blocked(provider_id, decision["error_code"])

            provider = providers[provider_id]
            probe = probes[provider_id]
            provider_context = self._context_for(context, provider_id)
            username = self._username_for(usernames, provider_id)
            session = provider.session_status(provider_context, probe, username)
            decision = self._transition(
                "session", context, providers, common,
                provider=provider_id, session=self._session_facts(session),
                # The shared ABI uses its original macOS name for desktop priority.
                prefer_this_mac=provider_id == "dorm" and automatic and operation == "login",
                now=self.clock(),
            )
            if decision["action"] == "unchanged":
                result = AuthResult(
                    AuthOutcome.UNCHANGED, provider_id,
                    session_state=SessionState.ONLINE,
                    error_code=decision["error_code"],
                    online_device_count=session.online_device_count,
                    online_device_limit=session.online_device_limit,
                )
            elif decision["action"] == "credential":
                result = self._login_provider(
                    context, provider_context, providers, common,
                    provider, probe, username, credential_loaders,
                )
            else:
                result = self._blocked(
                    provider_id, decision.get("error_code") or "INTERNAL_ERROR", session=session
                )
            with self._generation_lock:
                completion = self._send(
                    "complete", generation=common["generation"], provider=provider_id,
                    outcome=result.outcome.value, error_code=result.error_code or None,
                    retryable=result.retryable,
                    session={
                        "state": result.session_state.value,
                        "session_matches": (
                            result.account_match is True and provider_context.source_route_bound
                            and bool(provider_context.source_ip)
                            and result.client_ip == provider_context.source_ip
                        ),
                    },
                    now=self.clock(), jitter=self.jitter() if result.retryable else 0.0,
                )
                if completion["action"] == "blocked":
                    return self._blocked(provider_id, completion["error_code"])
            return result
        except RustCoreError as error:
            return self._blocked(requested_provider, error.code)
        finally:
            self._lock.release()

    def _login_provider(
        self,
        context: Context,
        provider_context: NetworkContext,
        providers: Mapping[str, NetworkAuthProvider],
        common: dict[str, Any],
        provider: NetworkAuthProvider,
        probe: ProviderProbe,
        username: str,
        credential_loaders: CredentialLoaders,
    ) -> AuthResult:
        provider_id = provider.provider_id
        with self._generation_lock:
            if self.providers.get(provider_id) is not provider:
                return self._blocked(provider_id, "OPERATION_CANCELLED")
            gate = self._transition(
                "credential", context, providers, common,
                provider=provider_id, now=self.clock(),
            )
            if gate["action"] != "login":
                return self._blocked(provider_id, gate["error_code"])
            loader = (
                credential_loaders.get(provider_id)
                if isinstance(credential_loaders, Mapping)
                else credential_loaders
            )
            credential = loader() if loader else None
            if credential is None or not credential.reveal():
                return self._blocked(provider_id, "CRED_MISSING")
        valid = self._send("validate", generation=common["generation"], provider=provider_id)
        if valid["action"] != "ready":
            return self._blocked(provider_id, valid["error_code"])
        result = provider.login(provider_context, probe, username, credential)
        return result if result.provider_id == provider_id else self._blocked(provider_id, "INTERNAL_ERROR")

    def logout(
        self,
        context: Context,
        username: Usernames,
        *,
        requested_provider: str,
    ) -> AuthResult:
        if not self._lock.acquire(blocking=False):
            return self._blocked(requested_provider, "OPERATION_IN_PROGRESS")
        try:
            common = {
                "generation": self._context_generation(context),
                "operation": "logout",
                "requested": self._requested(requested_provider),
            }
            providers = self.providers
            decision, probes = self._select(context, providers, common)
            provider_id = decision.get("provider") or requested_provider
            if decision["action"] != "logout":
                return self._blocked(provider_id, decision["error_code"])
            provider = providers[provider_id]
            valid = self._send("validate", generation=common["generation"], provider=provider_id)
            if valid["action"] != "ready":
                return self._blocked(provider_id, valid["error_code"])
            result = provider.logout(
                self._context_for(context, provider_id),
                probes[provider_id],
                self._username_for(username, provider_id),
            )
            completed = self._send(
                "complete", generation=common["generation"], operation="logout", provider=provider_id
            )
            if completed["action"] == "blocked":
                return self._blocked(provider_id, completed["error_code"])
            return result if result.provider_id == provider_id else self._blocked(provider_id, "INTERNAL_ERROR")
        except RustCoreError as error:
            return self._blocked(requested_provider, error.code)
        finally:
            self._lock.release()

    def status(self, context: Context, usernames: Usernames) -> CoordinatorStatus:
        if not self._lock.acquire(blocking=False):
            return self._status_error("OPERATION_IN_PROGRESS")
        try:
            generation = self._context_generation(context)
            common = {"generation": generation, "operation": "status"}
            providers = self.providers
            decision, probes = self._select(context, providers, common)
            if decision["action"] == "blocked":
                return self._status_error(decision["error_code"])

            provider_status: dict[str, CoordinatorProviderStatus] = {}
            auto_login_provider = None
            for provider_id, row in decision["rows"].items():
                if row["state"] == "query":
                    session = providers[provider_id].session_status(
                        self._context_for(context, provider_id),
                        probes[provider_id],
                        self._username_for(usernames, provider_id),
                    )
                    completed = self._transition(
                        "session", context, providers, common,
                        provider=provider_id, session=self._session_facts(session),
                    )
                    if completed["action"] == "blocked":
                        return self._status_error(completed["error_code"])
                    auto_login_provider = completed.get("auto_login_provider")
                else:
                    session = SessionResult(
                        SessionState(row["state"]), error_code=row.get("error_code") or ""
                    )
                provider_status[provider_id] = CoordinatorProviderStatus(row["enabled"], session)

            with self._generation_lock:
                valid = self._send("validate", generation=generation)
                if valid["action"] != "ready":
                    return self._status_error(valid["error_code"])
                return CoordinatorStatus(
                    network_context=decision["network_context"], providers=provider_status,
                    generation=generation, auto_login_provider=auto_login_provider,
                )
        except RustCoreError as error:
            return self._status_error(error.code)
        finally:
            self._lock.release()

    def _select(
        self,
        context: Context,
        providers: Mapping[str, NetworkAuthProvider],
        common: dict[str, Any],
    ) -> tuple[dict[str, Any], dict[str, ProviderProbe]]:
        decision = self._transition("prepare", context, providers, common)
        if decision["action"] != "probe":
            return decision, {}
        probes: dict[str, ProviderProbe] = {}
        for provider_id in decision["providers"]:
            valid = self._send("validate", generation=common["generation"], provider=provider_id)
            if valid["action"] != "ready":
                return valid, {}
            probe = providers[provider_id].probe_environment(self._context_for(context, provider_id))
            if probe.provider_id != provider_id:
                raise RustCoreError("INTERNAL_ERROR")
            probes[provider_id] = probe
        return (
            self._transition(
                "select", context, providers, common,
                probes=[
                    self._probe_facts(probe, self._context_for(context, probe.provider_id))
                    for probe in probes.values()
                ],
                now=self.clock(),
            ),
            probes,
        )

    def _transition(
        self,
        step: str,
        context: Context,
        providers: Mapping[str, NetworkAuthProvider],
        common: dict[str, Any],
        **data: Any,
    ) -> dict[str, Any]:
        with self._generation_lock:
            settings = self.settings
            enabled = {"dorm": settings.dorm_enabled, "teaching": settings.teaching_enabled}
            return self._send(
                step, **common, **data, automatic_enabled=settings.automatic_enabled,
                paused=settings.paused,
                providers=[
                    {
                        "id": provider_id, "enabled": enabled.get(provider_id, False),
                        "environment_verified": self._context_for(
                            context, provider_id
                        ).portal_identity_verified,
                    }
                    for provider_id in providers
                ],
            )

    def _send(self, step: str, **args: Any) -> dict[str, Any]:
        with self._generation_lock:
            if self._machine is None:
                self._machine = call("coordinator.new", {"generation": self._generation})["machine"]
            elif self._machine["generation"] != self._generation:
                synchronized = call(
                    "coordinator.network_changed",
                    {"generation": self._generation, "machine": self._machine},
                )
                self._machine = synchronized["machine"]
            response = call(f"coordinator.{step}", {**args, "machine": self._machine})
            self._machine = response["machine"]
            return response["decision"]

    @staticmethod
    def _context_for(context: Context, provider_id: str) -> NetworkContext:
        return context if isinstance(context, NetworkContext) else context.get(provider_id, NetworkContext(-1))

    @staticmethod
    def _context_generation(context: Context) -> int | None:
        if isinstance(context, NetworkContext):
            return context.generation if context.generation >= 0 else None
        generations = {item.generation for item in context.values()}
        if len(generations) == 1:
            generation = generations.pop()
            return generation if generation >= 0 else None
        return None

    @staticmethod
    def _username_for(usernames: Usernames, provider_id: str) -> str:
        return usernames.get(provider_id, "") if isinstance(usernames, Mapping) else usernames

    @staticmethod
    def _requested(provider_id: str) -> str | None:
        return None if provider_id == "auto" else provider_id

    @staticmethod
    def _probe_facts(probe: ProviderProbe, context: NetworkContext) -> dict[str, Any]:
        return {
            "id": probe.provider_id,
            "support": "supported" if probe.support == Support.VERIFIED else probe.support.value,
            "confidence": "verified" if probe.support == Support.VERIFIED else "unknown",
            "source_verified": bool(probe.source_ip or (context.source_route_bound and context.source_ip)),
            "error_code": probe.error_code or None,
        }

    @staticmethod
    def _session_facts(session: SessionResult) -> dict[str, Any]:
        return {
            "state": session.state.value,
            "account_match": session.account_match,
            "account_conflict": getattr(session, "account_conflict", False),
            "exact_online_record_present": getattr(session, "exact_online_record_present", None),
            "error_code": session.error_code or None,
        }

    def _status_error(self, error_code: str) -> CoordinatorStatus:
        return CoordinatorStatus("unknown", {}, self.generation, error_code=error_code)

    @staticmethod
    def _blocked(
        provider_id: str, error_code: str, *, session: SessionResult | None = None
    ) -> AuthResult:
        return AuthResult(
            AuthOutcome.BLOCKED, provider_id, error_code=error_code,
            session_state=getattr(session, "state", SessionState.UNKNOWN),
            online_device_count=getattr(session, "online_device_count", None),
            online_device_limit=getattr(session, "online_device_limit", None),
        )
