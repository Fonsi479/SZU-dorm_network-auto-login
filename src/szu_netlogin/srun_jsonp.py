"""Python adapter for the shared SRun JSONP parser."""

from __future__ import annotations

import base64
from typing import Any

from .rust_core import RustCoreError, call


MAX_JSONP_BYTES = 64 * 1024


class JSONPError(ValueError):
    error_code = "SRUN_JSONP_MALFORMED"


def response_body_input(payload: bytes) -> dict[str, Any]:
    if len(payload) > MAX_JSONP_BYTES:
        return {"body_oversized": True}
    return {"body": base64.b64encode(payload).decode("ascii")}


def decode_jsonp(payload: str | bytes, expected_callback: str) -> dict[str, Any]:
    raw = payload.encode("utf-8") if isinstance(payload, str) else payload
    try:
        return call("teaching.decode_jsonp", {
            "callback": expected_callback,
            **response_body_input(raw),
        })["payload"]
    except RustCoreError as exc:
        if exc.code == JSONPError.error_code:
            raise JSONPError(exc.code) from None
        raise
