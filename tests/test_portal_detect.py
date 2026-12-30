from __future__ import annotations

import socket
import unittest
from unittest.mock import Mock, patch

import requests

from src.szu_netlogin.portal_detect import (
    PARTIAL_EGRESS_REASON,
    GatewayProbe,
    InternetProbe,
    NetworkStatus,
    _probe_campus_internet,
    _probe_gateway,
    _probe_urls,
    classify_network_environment,
    check_gateway_reachable,
    check_internet,
    current_route_source,
    probe_campus_egress_direct,
)


class CampusInternetProbeTests(unittest.TestCase):
    def test_single_generic_http_200_does_not_prove_connectivity(self) -> None:
        response = Mock(status_code=200, text="<title>上网认证</title>", url="http://example.test/")
        response.headers = {}
        session = Mock()
        session.get.return_value = response
        result = _probe_urls(session, ["http://example.test/"], 3, "default", "172.24.1.2")
        self.assertFalse(result.ok)
        self.assertTrue(result.portal_redirect)
    @patch("src.szu_netlogin.portal_detect.probe_network")
    def test_check_internet_defers_timeout_to_probe_network(
        self,
        probe_network: Mock,
    ) -> None:
        config = {"network": {"timeout_seconds": 9}}
        probe_network.return_value = NetworkStatus(True, True)

        self.assertTrue(check_internet(config))

        probe_network.assert_called_once_with(config, timeout_seconds=None)

    @patch("src.szu_netlogin.portal_detect._probe_gateway")
    def test_check_gateway_reachable_uses_configured_timeout(
        self,
        probe_gateway: Mock,
    ) -> None:
        config = {"network": {"timeout_seconds": 9}}
        probe_gateway.return_value = GatewayProbe(True)

        self.assertTrue(check_gateway_reachable(config))

        probe_gateway.assert_called_once_with(config, 9)

    @patch("src.szu_netlogin.portal_detect._build_session")
    @patch("src.szu_netlogin.portal_detect._probe_urls")
    def test_internet_probe_uses_default_network_path(
        self,
        probe_urls: Mock,
        build_session: Mock,
    ) -> None:
        probe_urls.return_value = InternetProbe(True, "ok", route="default")

        result = _probe_campus_internet({}, "172.24.9.84", 3)

        self.assertTrue(result.ok)
        self.assertEqual(result.route, "default")
        build_session.assert_called_once_with("", trust_env=True)
        self.assertEqual(probe_urls.call_args.kwargs["route"], "default")

    @patch("src.szu_netlogin.portal_detect._build_session")
    @patch("src.szu_netlogin.portal_detect._probe_urls")
    def test_default_path_failure_logs_once(
        self,
        probe_urls: Mock,
        _build_session: Mock,
    ) -> None:
        probe_urls.return_value = InternetProbe(False, "baidu=timeout", route="default")

        result = _probe_campus_internet({}, "172.24.9.84", 3)

        self.assertFalse(result.ok)
        self.assertEqual(result.route, "default")
        probe_urls.assert_called_once()

    @patch("src.szu_netlogin.portal_detect._build_session")
    @patch("src.szu_netlogin.portal_detect._probe_urls")
    def test_direct_recovery_probe_binds_campus_source_and_disables_proxies(
        self,
        probe_urls: Mock,
        build_session: Mock,
    ) -> None:
        probe_urls.return_value = InternetProbe(False, "timeout", route="campus-direct")

        result = probe_campus_egress_direct({}, "172.24.9.84", 3)

        self.assertFalse(result.ok)
        build_session.assert_called_once_with("172.24.9.84", trust_env=False)
        self.assertEqual(probe_urls.call_args.kwargs["route"], "campus-direct")
        self.assertFalse(probe_urls.call_args.kwargs["log_details"])

    @patch("src.szu_netlogin.portal_detect._build_session")
    def test_direct_recovery_probe_separates_partial_from_failed_egress(self, build_session: Mock) -> None:
        reachable = Mock(status_code=200, headers={}, text="<html>ok</html>")

        def get(url, **_kwargs):
            if "baidu" not in url or not self.baidu_reachable:
                raise requests.Timeout("synthetic")
            reachable.url = url
            return reachable

        build_session.return_value.get.side_effect = get
        for self.baidu_reachable, partial in ((True, True), (False, False)):
            with self.subTest(partial=partial):
                result = probe_campus_egress_direct({}, "172.24.9.84", 3)
                self.assertFalse(result.ok)
                self.assertEqual(result.reason == PARTIAL_EGRESS_REASON, partial)

    @patch("src.szu_netlogin.portal_detect.socket.socket")
    def test_route_source_sends_nothing_and_is_empty_without_a_route(self, socket_factory: Mock) -> None:
        probe = socket_factory.return_value.__enter__.return_value
        probe.getsockname.return_value = ("172.24.9.84", 50000)
        self.assertEqual(current_route_source(), "172.24.9.84")
        socket_factory.assert_called_once_with(socket.AF_INET, socket.SOCK_DGRAM)
        self.assertEqual([item[0] for item in probe.method_calls], ["connect", "getsockname"])

        probe.connect.side_effect = OSError("no route")
        self.assertEqual(current_route_source(), "")

    @patch("src.szu_netlogin.portal_detect._build_session")
    def test_direct_recovery_probe_rejects_unverified_source_without_socket(
        self,
        build_session: Mock,
    ) -> None:
        result = probe_campus_egress_direct({}, "198.51.100.8", 3)

        self.assertFalse(result.ok)
        self.assertEqual(result.reason, "source_ip_unverified")
        build_session.assert_not_called()

    @patch("src.szu_netlogin.portal_detect.get_logger")
    @patch("src.szu_netlogin.portal_detect.socket.create_connection")
    def test_gateway_probe_accepts_any_source_ip(
        self,
        create_connection: Mock,
        _get_logger: Mock,
    ) -> None:
        sock = Mock()
        sock.getsockname.return_value = ("198.18.0.1", 54321)
        create_connection.return_value.__enter__.return_value = sock

        result = _probe_gateway({"network": {"dorm_gateway_hosts": ["172.30.255.42"]}}, 3)

        self.assertTrue(result.reachable)
        self.assertEqual(result.source_ip, "198.18.0.1")

    @patch("src.szu_netlogin.portal_detect.get_current_wifi_ssid", return_value="SZU_CTC&CMCC")
    def test_environment_allows_configured_dorm_wifi(self, _ssid: Mock) -> None:
        config = {
            "network": {
                "campus_wifi_names": ["SZU_CTC&CMCC"],
            }
        }
        status = NetworkStatus(True, False, source_ip="172.24.182.13")

        environment = classify_network_environment(config, status)

        self.assertEqual(environment.label, "宿舍网络")
        self.assertTrue(environment.auto_login_available)

    @patch("src.szu_netlogin.portal_detect.get_current_wifi_ssid", return_value="")
    def test_environment_requires_campus_source_ip(self, _ssid: Mock) -> None:
        status = NetworkStatus(
            True,
            False,
            source_ip="198.18.0.1",
        )

        environment = classify_network_environment({}, status)

        self.assertEqual(environment.label, "未验证的网关网络")
        self.assertFalse(environment.auto_login_available)


if __name__ == "__main__":
    unittest.main()
