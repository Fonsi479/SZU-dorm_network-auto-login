"""Python adapters for the shared SRun BX1 implementation."""

from __future__ import annotations

import base64
from dataclasses import dataclass

from .rust_core import call


STANDARD_BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
SRUN_BASE64_ALPHABET = "LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA"


@dataclass(frozen=True, repr=False)
class SRunDerivedFields:
    password: str
    info: str
    checksum: str

    def __repr__(self) -> str:
        return "SRunDerivedFields(<redacted>)"


def hmac_md5_hex(password: str, challenge: str) -> str:
    return call("teaching.hmac_md5", {
        "password": password, "challenge": challenge,
    })["value"]


def xencode(message: str, key: str) -> bytes:
    result = call("teaching.xencode", {"message": message, "key": key})
    return base64.b64decode(result["value"], validate=True)


def srun_base64(data: bytes) -> str:
    return call("teaching.custom_base64", {"bytes": base64.b64encode(data).decode("ascii")})["value"]


def stable_info_json(username: str, password: str, ip: str, acid: str) -> str:
    return call("teaching.info_json", {
        "username": username, "password": password, "ip": ip, "acid": acid,
    })["value"]


def derive_login_fields(
    *, username: str, password: str, ip: str, acid: str, challenge: str, n: str = "200", type_: str = "1"
) -> SRunDerivedFields:
    result = call("teaching.derive", {
        "username": username,
        "password": password,
        "ip": ip,
        "acid": acid,
        "challenge": challenge,
        "n": n,
        "type": type_,
    })
    return SRunDerivedFields(result["password"], result["info"], result["checksum"])
