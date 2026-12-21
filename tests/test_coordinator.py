from __future__ import annotations

import threading
import unittest

from src.szu_netlogin.contracts import (
    AuthOutcome,
    AuthResult,
    CredentialHandle,
    NetworkContext,
    ProviderProbe,
    SessionResult,
    SessionState,
    Support,
)
from src.szu_netlogin.coordinator import CampusNetworkCoordinator, CoordinatorSettings


class StubProvider:
    def __init__(self, provider_id, support=Support.VERIFIED, session=SessionState.OFFLINE, login_result=None):
        self.provider_id = provider_id
        self.support = support
        self.session = session
        self.login_result = login_result or AuthResult(AuthOutcome.SUCCEEDED, provider_id)
        self.probe_calls = 0
        self.login_calls = 0
        self.session_calls = 0
        self.cancelled = []

    def probe_environment(self, context):
        self.probe_calls += 1
        return ProviderProbe(self.provider_id, self.support, source_ip="198.51.100.1")

    def session_status(self, context, probe, username):
        self.session_calls += 1
        return SessionResult(self.session, account_match=True if self.session == SessionState.ONLINE else None)

    def login(self, context, probe, username, credential):
        self.login_calls += 1
        return self.login_result

    def logout(self, context, probe, username):
        return AuthResult(AuthOutcome.SUCCEEDED, self.provider_id)

    def cancel_pending_operations(self, generation):
        self.cancelled.append(generation)


class CredentialSpy:
    def __init__(self):
        self.calls = 0

    def __call__(self):
        self.calls += 1
        return CredentialHandle("synthetic-only")


class CoordinatorTests(unittest.TestCase):
    def context(self):
        return NetworkContext(0)

    def test_teaching_is_disabled_by_default_with_zero_credential_reads(self):
        spy = CredentialSpy()
        provider = StubProvider("teaching")
        result = CampusNetworkCoordinator([provider]).login(
            self.context(), "synthetic", spy
        )
        self.assertEqual(result.error_code, "PROVIDER_DISABLED")
        self.assertEqual(spy.calls, 0)
        self.assertEqual(provider.probe_calls, 0)

    def test_explicit_disabled_provider_is_not_probed(self):
        dorm = StubProvider("dorm", support=Support.UNSUPPORTED)
        teaching = StubProvider("teaching")
        result = CampusNetworkCoordinator([dorm, teaching]).login(
            self.context(),
            "synthetic",
            CredentialSpy(),
            requested_provider="teaching",
        )
        self.assertEqual(result.error_code, "PROVIDER_DISABLED")
        self.assertEqual(teaching.probe_calls, 0)

    def test_non_campus_has_zero_credential_reads(self):
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([
            StubProvider("dorm", support=Support.UNSUPPORTED)
        ]).login(self.context(), "synthetic", spy)
        self.assertEqual(result.error_code, "ENV_NON_CAMPUS")
        self.assertEqual(spy.calls, 0)

    def test_two_verified_providers_are_ambiguous(self):
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([
            StubProvider("dorm"), StubProvider("teaching")
        ], settings=CoordinatorSettings(teaching_enabled=True)).login(self.context(), "synthetic", spy)
        self.assertEqual(result.error_code, "ENV_AMBIGUOUS")
        self.assertEqual(spy.calls, 0)

    def test_unknown_session_has_zero_credential_reads(self):
        spy = CredentialSpy()
        provider = StubProvider("dorm", session=SessionState.UNKNOWN)
        result = CampusNetworkCoordinator([provider]).login(self.context(), "synthetic", spy)
        self.assertEqual(result.error_code, "SESSION_UNKNOWN")
        self.assertEqual((spy.calls, provider.login_calls), (0, 0))

    def test_already_online_has_zero_credential_reads(self):
        spy = CredentialSpy()
        provider = StubProvider("dorm", session=SessionState.ONLINE)
        result = CampusNetworkCoordinator([provider]).login(self.context(), "synthetic", spy)
        self.assertEqual(result.outcome, AuthOutcome.UNCHANGED)
        self.assertEqual((spy.calls, provider.login_calls), (0, 0))

    def test_stale_dorm_recovery_requires_exact_absence_and_known_free_slot(self):
        class StaleDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                self.session_calls += 1
                return SessionResult(
                    SessionState.ONLINE,
                    account_match=False,
                    exact_online_record_present=False,
                    online_device_count=2,
                    online_device_limit=3,
                )

        provider = StaleDormProvider("dorm")
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([provider]).recover_stale_dorm_session(
            self.context(), "synthetic", spy
        )

        self.assertEqual(result.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual((spy.calls, provider.login_calls), (1, 1))

    def test_stale_dorm_recovery_blocks_confirmed_account_conflict(self):
        class ConflictingDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                return SessionResult(
                    SessionState.ONLINE,
                    account_match=False,
                    account_conflict=True,
                    exact_online_record_present=False,
                    online_device_count=2,
                    online_device_limit=3,
                )

        provider = ConflictingDormProvider("dorm")
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([provider]).recover_stale_dorm_session(
            self.context(), "synthetic", spy
        )

        self.assertEqual(result.error_code, "SESSION_UNKNOWN")
        self.assertEqual((spy.calls, provider.login_calls), (0, 0))

    def test_stale_dorm_recovery_blocks_existing_exact_record_without_credentials(self):
        class ExistingDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                return SessionResult(
                    SessionState.ONLINE,
                    account_match=True,
                    exact_online_record_present=True,
                    online_device_count=1,
                    online_device_limit=3,
                )

        provider = ExistingDormProvider("dorm")
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([provider]).recover_stale_dorm_session(
            self.context(), "synthetic", spy
        )

        self.assertEqual(result.error_code, "NET_CAMPUS_EGRESS_UNAVAILABLE")
        self.assertEqual((spy.calls, provider.login_calls), (0, 0))

    def test_stale_dorm_recovery_still_observes_cooldown_regardless_of_count(self):
        class GuardedDormProvider(StubProvider):
            current = SessionResult(
                SessionState.UNKNOWN,
                exact_online_record_present=False,
                online_device_count=None,
                online_device_limit=3,
            )

            def session_status(self, context, probe, username):
                return self.current

        provider = GuardedDormProvider("dorm")
        coordinator = CampusNetworkCoordinator([provider])
        unknown_spy = CredentialSpy()
        unknown = coordinator.recover_stale_dorm_session(
            self.context(), "synthetic", unknown_spy
        )
        provider.current = SessionResult(
            SessionState.OFFLINE,
            exact_online_record_present=False,
            online_device_count=3,
            online_device_limit=3,
        )
        full_spy = CredentialSpy()
        full = coordinator.recover_stale_dorm_session(
            self.context(), "synthetic", full_spy
        )

        self.assertEqual(unknown.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual(full.error_code, "PROVIDER_BACKING_OFF")
        self.assertEqual((unknown_spy.calls, full_spy.calls, provider.login_calls), (1, 0, 1))

    def test_offline_reads_one_credential_and_logs_in_once(self):
        spy = CredentialSpy()
        provider = StubProvider("dorm")
        result = CampusNetworkCoordinator([provider]).login(self.context(), "synthetic", spy)
        self.assertEqual(result.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual((spy.calls, provider.login_calls), (1, 1))

    def test_unknown_session_blocks_even_with_a_device_limit_code(self):
        class FullDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                self.session_calls += 1
                return SessionResult(
                    SessionState.UNKNOWN,
                    error_code="AUTH_DEVICE_LIMIT",
                    online_device_count=3,
                    online_device_limit=3,
                )

        provider = FullDormProvider("dorm")
        spy = CredentialSpy()
        result = CampusNetworkCoordinator([provider]).login(
            self.context(), "synthetic", spy, requested_provider="dorm"
        )

        self.assertEqual(result.error_code, "AUTH_DEVICE_LIMIT")
        self.assertEqual((spy.calls, provider.login_calls), (0, 0))
        self.assertEqual((result.online_device_count, result.online_device_limit), (3, 3))

    def test_offline_dorm_login_ignores_capacity_in_manual_and_automatic_modes(self):
        class FullDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                self.session_calls += 1
                return SessionResult(
                    SessionState.OFFLINE,
                    online_device_count=3,
                    online_device_limit=3,
                )

        for manual in (True, False):
            provider = FullDormProvider("dorm")
            spy = CredentialSpy()
            result = CampusNetworkCoordinator([provider]).login(
                self.context(), "synthetic", spy, manual=manual
            )
            self.assertEqual(result.outcome, AuthOutcome.SUCCEEDED)
            self.assertEqual((spy.calls, provider.login_calls), (1, 1))

    def test_priority_retry_requires_verified_account_address_and_same_network(self):
        for scenario in ("account", "address", "network", "manual", "unbound", "rejected"):
            with self.subTest(scenario=scenario):
                now = [0.0]
                provider = StubProvider("dorm", login_result=AuthResult(
                    AuthOutcome.FAILED if scenario == "rejected" else AuthOutcome.SUCCEEDED,
                    "dorm", session_state=SessionState.ONLINE,
                    account_match=scenario != "account",
                    client_ip="198.51.100.2" if scenario == "address" else "198.51.100.1",
                    error_code="AUTH_DEVICE_LIMIT" if scenario == "rejected" else "",
                ))
                coordinator = CampusNetworkCoordinator([provider], clock=lambda: now[0])
                context = NetworkContext(
                    0, source_ip="198.51.100.1", source_route_bound=scenario != "unbound"
                )
                spy = CredentialSpy()
                coordinator.login(context, "synthetic", spy, manual=scenario == "manual")
                if scenario == "network":
                    context = NetworkContext(coordinator.advance_generation(), source_ip="198.51.100.1", source_route_bound=True)
                now[0] = 30.0
                result = coordinator.login(context, "synthetic", spy)
                self.assertEqual(result.error_code, "PROVIDER_BACKING_OFF")
                self.assertEqual((spy.calls, provider.login_calls), (1, 1))

    def test_legacy_force_login_is_dorm_only_and_respects_unknown_session(self):
        teaching = StubProvider("teaching")
        teaching_result = CampusNetworkCoordinator(
            [teaching], settings=CoordinatorSettings(teaching_enabled=True)
        ).force_login(self.context(), "synthetic", CredentialSpy(), requested_provider="teaching")
        self.assertEqual(teaching_result.error_code, "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED")
        self.assertEqual(teaching.login_calls, 0)

        class UnknownDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                return SessionResult(SessionState.UNKNOWN, error_code="SESSION_UNKNOWN")

        unknown = UnknownDormProvider("dorm")
        unknown_result = CampusNetworkCoordinator([unknown]).force_login(
            self.context(), "synthetic", CredentialSpy()
        )
        self.assertEqual(unknown_result.error_code, "SESSION_UNKNOWN")
        self.assertEqual(unknown.login_calls, 0)

        class InformationalLimitDormProvider(StubProvider):
            def session_status(self, context, probe, username):
                return SessionResult(
                    SessionState.OFFLINE,
                    online_device_count=3,
                    online_device_limit=3,
                )

        informational = InformationalLimitDormProvider("dorm")
        informational_result = CampusNetworkCoordinator([informational]).force_login(
            self.context(), "synthetic", CredentialSpy()
        )
        self.assertEqual(informational_result.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual(informational.login_calls, 1)

    def test_stale_generation_has_zero_credential_reads(self):
        spy = CredentialSpy()
        coordinator = CampusNetworkCoordinator([StubProvider("dorm")])
        coordinator.advance_generation()
        result = coordinator.login(self.context(), "synthetic", spy)
        self.assertEqual(result.error_code, "ENV_NETWORK_CHANGED")
        self.assertEqual(spy.calls, 0)

    def test_generation_change_after_session_check_prevents_credential_read(self):
        reached_state_check = threading.Event()
        release_state_check = threading.Event()

        class RacingSession:
            account_match = None
            error_code = ""

            @property
            def state(self):
                # The adapter collects the provider's session facts once,
                # then the Rust gate runs before any credential can be read.
                reached_state_check.set()
                release_state_check.wait(timeout=2)
                return SessionState.OFFLINE

        class RacingProvider(StubProvider):
            def session_status(self, context, probe, username):
                return RacingSession()

        spy = CredentialSpy()
        coordinator = CampusNetworkCoordinator([RacingProvider("dorm")])
        results = []
        thread = threading.Thread(
            target=lambda: results.append(
                coordinator.login(self.context(), "synthetic", spy)
            )
        )
        thread.start()
        self.assertTrue(reached_state_check.wait(timeout=1))
        coordinator.advance_generation()
        release_state_check.set()
        thread.join(timeout=2)

        self.assertFalse(thread.is_alive())
        self.assertEqual(results[0].error_code, "ENV_NETWORK_CHANGED")
        self.assertEqual(spy.calls, 0)

    def test_retryable_failure_enters_provider_backoff(self):
        now = [100.0]
        provider = StubProvider(
            "dorm",
            login_result=AuthResult(AuthOutcome.FAILED, "dorm", error_code="NET_TIMEOUT", retryable=True),
        )
        coordinator = CampusNetworkCoordinator([provider], clock=lambda: now[0])
        coordinator.login(self.context(), "synthetic", CredentialSpy())
        second_spy = CredentialSpy()
        result = coordinator.login(self.context(), "synthetic", second_spy)
        self.assertEqual(result.error_code, "PROVIDER_BACKING_OFF")
        self.assertEqual(second_spy.calls, 0)

    def test_fatal_failure_stays_fused_across_generation(self):
        provider = StubProvider(
            "dorm",
            login_result=AuthResult(AuthOutcome.FAILED, "dorm", error_code="AUTH_BAD_PASSWORD"),
        )
        coordinator = CampusNetworkCoordinator([provider])
        coordinator.login(self.context(), "synthetic", CredentialSpy())
        coordinator.advance_generation()
        spy = CredentialSpy()
        result = coordinator.login(NetworkContext(1), "synthetic", spy)
        self.assertEqual(result.error_code, "AUTH_BAD_PASSWORD")
        self.assertEqual(spy.calls, 0)

    def test_dynamic_device_limit_result_is_rechecked_next_round(self):
        now = [100.0]
        provider = StubProvider(
            "dorm",
            login_result=AuthResult(
                AuthOutcome.BLOCKED,
                "dorm",
                error_code="AUTH_DEVICE_LIMIT",
            ),
        )
        coordinator = CampusNetworkCoordinator([provider], clock=lambda: now[0])
        first_spy = CredentialSpy()
        first = coordinator.login(self.context(), "synthetic", first_spy)

        now[0] += 120.0
        provider.login_result = AuthResult(AuthOutcome.SUCCEEDED, "dorm")
        second_spy = CredentialSpy()
        second = coordinator.login(self.context(), "synthetic", second_spy)

        self.assertEqual(first.error_code, "AUTH_DEVICE_LIMIT")
        self.assertEqual(second.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual((first_spy.calls, second_spy.calls), (1, 1))
        self.assertEqual(provider.login_calls, 2)

    def test_logout_is_rejected_while_login_is_in_progress(self):
        started = threading.Event()
        release = threading.Event()

        class BlockingProvider(StubProvider):
            def login(self, context, probe, username, credential):
                started.set()
                release.wait(timeout=2)
                return AuthResult(AuthOutcome.SUCCEEDED, self.provider_id)

        provider = BlockingProvider("dorm")
        coordinator = CampusNetworkCoordinator([provider])
        thread = threading.Thread(
            target=lambda: coordinator.login(self.context(), "synthetic", CredentialSpy())
        )
        thread.start()
        self.assertTrue(started.wait(timeout=1))
        result = coordinator.logout(self.context(), "synthetic", requested_provider="dorm")
        release.set()
        thread.join(timeout=2)
        self.assertEqual(result.error_code, "OPERATION_IN_PROGRESS")

    def test_status_is_rejected_while_login_is_in_progress(self):
        started = threading.Event()
        release = threading.Event()

        class BlockingProvider(StubProvider):
            def login(self, context, probe, username, credential):
                started.set()
                release.wait(timeout=2)
                return AuthResult(AuthOutcome.SUCCEEDED, self.provider_id)

        provider = BlockingProvider("dorm")
        coordinator = CampusNetworkCoordinator([provider])
        thread = threading.Thread(
            target=lambda: coordinator.login(
                self.context(), "synthetic", CredentialSpy()
            )
        )
        thread.start()
        self.assertTrue(started.wait(timeout=1))
        status = coordinator.status(self.context(), "synthetic")
        release.set()
        thread.join(timeout=2)
        self.assertEqual(status.error_code, "OPERATION_IN_PROGRESS")
        self.assertFalse(thread.is_alive())

    def test_status_owns_provider_selection_without_credentials(self):
        dorm = StubProvider("dorm", session=SessionState.OFFLINE)
        teaching = StubProvider("teaching", support=Support.UNSUPPORTED)
        coordinator = CampusNetworkCoordinator([dorm, teaching])

        status = coordinator.status(
            {"dorm": self.context(), "teaching": self.context()},
            {"dorm": "synthetic-dorm", "teaching": "synthetic-teaching"},
        )

        self.assertEqual(status.network_context, "dorm")
        self.assertEqual(status.auto_login_provider, "dorm")
        self.assertEqual(status.providers["dorm"].session.state, SessionState.OFFLINE)
        self.assertFalse(status.providers["teaching"].enabled)
        self.assertEqual((dorm.session_calls, teaching.session_calls), (1, 0))

    def test_status_generation_change_returns_no_stale_provider_data(self):
        reached_state_check = threading.Event()
        release_state_check = threading.Event()

        class RacingSession:
            account_match = None
            error_code = ""

            @property
            def state(self):
                reached_state_check.set()
                release_state_check.wait(timeout=2)
                return SessionState.OFFLINE

        class RacingProvider(StubProvider):
            def session_status(self, context, probe, username):
                return RacingSession()

        coordinator = CampusNetworkCoordinator([RacingProvider("dorm")])
        statuses = []
        thread = threading.Thread(
            target=lambda: statuses.append(
                coordinator.status(self.context(), "synthetic")
            )
        )
        thread.start()
        self.assertTrue(reached_state_check.wait(timeout=1))
        new_generation = coordinator.advance_generation()
        release_state_check.set()
        thread.join(timeout=2)

        self.assertFalse(thread.is_alive())
        self.assertEqual(statuses[0].error_code, "ENV_NETWORK_CHANGED")
        self.assertEqual(statuses[0].generation, new_generation)
        self.assertEqual(statuses[0].providers, {})

    def test_login_mapping_opens_only_coordinator_selected_credential(self):
        dorm = StubProvider("dorm")
        teaching = StubProvider("teaching", support=Support.UNSUPPORTED)
        dorm_spy = CredentialSpy()
        teaching_spy = CredentialSpy()
        coordinator = CampusNetworkCoordinator([dorm, teaching])

        result = coordinator.login(
            {"dorm": self.context(), "teaching": self.context()},
            {"dorm": "synthetic-dorm", "teaching": "synthetic-teaching"},
            {"dorm": dorm_spy, "teaching": teaching_spy},
        )

        self.assertEqual(result.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual((dorm_spy.calls, teaching_spy.calls), (1, 0))

    def test_auto_logout_selection_stays_inside_coordinator(self):
        dorm = StubProvider("dorm")
        teaching = StubProvider("teaching", support=Support.UNSUPPORTED)
        coordinator = CampusNetworkCoordinator([dorm, teaching])

        result = coordinator.logout(
            {"dorm": self.context(), "teaching": self.context()},
            {"dorm": "synthetic-dorm", "teaching": "synthetic-teaching"},
            requested_provider="auto",
        )

        self.assertEqual(result.outcome, AuthOutcome.SUCCEEDED)
        self.assertEqual(result.provider_id, "dorm")


if __name__ == "__main__":
    unittest.main()
