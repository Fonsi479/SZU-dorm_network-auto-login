"""In-process access to the shared SZUNET Rust core."""

from __future__ import annotations

import ctypes
import json
import re
import sys
import sysconfig
from functools import lru_cache
from pathlib import Path
from typing import Any


_WINDOWS_TARGETS = {
    "win-amd64": "x86_64-pc-windows-msvc",
    "win-arm64": "aarch64-pc-windows-msvc",
}
_ERROR_CODE = re.compile(r"[A-Za-z0-9_.-]{1,96}")
_MAX_ENVELOPE_BYTES = 8 * 1024 * 1024


class RustCoreError(ValueError):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def _library_path() -> Path:
    library_name = {
        "win32": "szu_core.dll",
        "darwin": "libszu_core.dylib",
        "linux": "libszu_core.so",
    }.get(sys.platform)
    if library_name is None:
        raise RustCoreError("CORE_UNAVAILABLE")
    if getattr(sys, "frozen", False):
        bundle_path = getattr(sys, "_MEIPASS", None)
        if not bundle_path:
            raise RustCoreError("CORE_UNAVAILABLE")
        return Path(bundle_path) / library_name
    target = Path(__file__).resolve().parents[2] / "rust" / "core" / "target"
    if sys.platform == "win32":
        triple = _WINDOWS_TARGETS.get(sysconfig.get_platform())
        if triple and (target / triple / "release" / library_name).is_file():
            return target / triple / "release" / library_name
    return target / "release" / library_name


@lru_cache(maxsize=1)
def _library() -> ctypes.CDLL:
    try:
        library = ctypes.CDLL(str(_library_path()))
        library.szu_core_call.argtypes = (
            ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
        )
        library.szu_core_call.restype = ctypes.c_void_p
        library.szu_core_free.argtypes = (ctypes.c_void_p, ctypes.c_size_t)
        library.szu_core_free.restype = None
    except (OSError, AttributeError):
        raise RustCoreError("CORE_UNAVAILABLE") from None
    try:
        version = _invoke(library, "health", {}).get("abiVersion")
    except RustCoreError:
        raise RustCoreError("CORE_ABI_MISMATCH") from None
    if type(version) is not int or version != 1:
        raise RustCoreError("CORE_ABI_MISMATCH")
    return library


def _invoke(library: ctypes.CDLL, operation: str, args: dict[str, Any]) -> dict[str, Any]:
    try:
        request = bytearray(json.dumps(
            {"op": operation, "args": args},
            ensure_ascii=False,
            allow_nan=False,
            separators=(",", ":"),
        ), "utf-8")
    except (TypeError, ValueError, RecursionError):
        raise RustCoreError("CORE_INVALID_REQUEST") from None
    request_buffer = (ctypes.c_ubyte * len(request)).from_buffer(request)
    response_len = ctypes.c_size_t()
    try:
        if len(request) > _MAX_ENVELOPE_BYTES:
            raise RustCoreError("CORE_INVALID_REQUEST")
        response_ptr = library.szu_core_call(request_buffer, len(request), ctypes.byref(response_len))
    finally:
        ctypes.memset(request_buffer, 0, len(request))
    if not response_ptr:
        raise RustCoreError("CORE_INTERNAL")
    try:
        if not 0 < response_len.value <= 2 * _MAX_ENVELOPE_BYTES:
            raise RustCoreError("CORE_INVALID_RESPONSE")
        try:
            response = json.loads(ctypes.string_at(response_ptr, response_len.value))
        except (UnicodeError, ValueError, RecursionError):
            raise RustCoreError("CORE_INVALID_RESPONSE") from None
    finally:
        library.szu_core_free(response_ptr, response_len.value)
    if not isinstance(response, dict) or type(response.get("ok")) is not bool:
        raise RustCoreError("CORE_INVALID_RESPONSE")
    if response["ok"] and isinstance(response.get("value"), dict):
        return response["value"]
    if not response["ok"]:
        code = response.get("error")
        if isinstance(code, str) and _ERROR_CODE.fullmatch(code):
            raise RustCoreError(code)
        raise RustCoreError("CORE_INTERNAL")
    raise RustCoreError("CORE_INVALID_RESPONSE")


def call(operation: str, args: dict[str, Any]) -> dict[str, Any]:
    return _invoke(_library(), operation, args)


def verify_abi() -> None:
    _library()
