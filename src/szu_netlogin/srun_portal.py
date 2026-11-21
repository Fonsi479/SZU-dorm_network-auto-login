"""Fail-closed SRun portal discovery and a source-bound HTTPS transport."""

from __future__ import annotations

import ipaddress
from dataclasses import dataclass
from typing import Mapping, Protocol
from urllib.parse import urljoin, urlparse

import requests

from .portal_detect import SourceAddressAdapter
from .rust_core import RustCoreError, call


SRUN_PORTAL_HOST = "net.szu.edu.cn"


class PortalDiscoveryError(ValueError):
    def __init__(self, error_code: str) -> None:
        super().__init__(error_code)
        self.error_code = error_code


@dataclass(frozen=True)
class PortalDiscovery:
    acid: str
    client_ip: str
    portal_host: str
    evidence: tuple[str, ...]


@dataclass(frozen=True)
class TransportResponse:
    status_code: int
    body: bytes
    headers: Mapping[str, str]


class SRunTransport(Protocol):
    def get(
        self, path: str, query: Mapping[str, str], *, source_ip: str, timeout: float
    ) -> TransportResponse: ...


def discover_portal(portal_url: str, html: str, source_ip: str) -> PortalDiscovery:
    return _discover("discover", portal_url, html, source_ip)


def probe_portal(
    portal_url: str,
    html: str,
    source_ip: str,
    *,
    portal_identity_verified: bool,
    source_route_bound: bool,
) -> PortalDiscovery:
    return _discover(
        "probe", portal_url, html, source_ip,
        portal_identity_verified=portal_identity_verified,
        source_route_bound=source_route_bound,
    )


def _discover(
    operation: str,
    portal_url: str,
    html: str,
    source_ip: str,
    **evidence: bool,
) -> PortalDiscovery:
    try:
        result = call(f"teaching.{operation}", {
            "portal_url": portal_url,
            "html": html,
            "source_ip": source_ip,
            "allowed_hosts": [SRUN_PORTAL_HOST],
            **evidence,
        })
    except RustCoreError as exc:
        raise PortalDiscoveryError(exc.code) from None
    return PortalDiscovery(
        result["acid"], result["client_ip"], result["portal_host"], tuple(result["evidence"])
    )


class RequestsSRunTransport:
    """HTTPS-only, no-proxy, redirect-blocking transport with source binding."""

    def __init__(self, base_url: str = "https://net.szu.edu.cn") -> None:
        parsed = urlparse(base_url)
        if parsed.scheme != "https" or (parsed.hostname or "").lower() != SRUN_PORTAL_HOST:
            raise ValueError("SRun base URL must be verified HTTPS portal host")
        self.base_url = base_url.rstrip("/") + "/"
        self.session = requests.Session()
        self.session.trust_env = False

    def get(
        self, path: str, query: Mapping[str, str], *, source_ip: str, timeout: float
    ) -> TransportResponse:
        _valid_ip(source_ip)
        adapter = SourceAddressAdapter(source_ip)
        self.session.mount("https://", adapter)
        target = urljoin(self.base_url, path.lstrip("/"))
        if (urlparse(target).hostname or "").lower() != SRUN_PORTAL_HOST:
            raise ValueError("cross-host authentication request blocked")
        response = self.session.get(
            target,
            params=dict(query),
            timeout=timeout,
            allow_redirects=False,
        )
        if 300 <= response.status_code < 400:
            raise requests.TooManyRedirects("authentication redirect blocked")
        return TransportResponse(response.status_code, response.content, dict(response.headers))


def _valid_ip(value: str) -> str:
    try:
        parsed = ipaddress.ip_address(value.strip())
    except ValueError as exc:
        raise PortalDiscoveryError("SRUN_CONFIG_MISSING_IP") from exc
    if parsed.version != 4:
        raise PortalDiscoveryError("SRUN_CONFIG_MISSING_IP")
    return str(parsed)
