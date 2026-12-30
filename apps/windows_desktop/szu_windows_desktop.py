"""Windows desktop entry point for the local TypeScript interface."""

from __future__ import annotations

import argparse
import logging
import os
import sys
from pathlib import Path
from unittest.mock import patch

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from apps.windows_desktop.desktop_backend import (  # noqa: E402
    STATUS_REFRESH_SECONDS,
    AutoLoginBackoff,
    DesktopBackend,
    bundled_path,
)
from src.szu_netlogin.config import _parse_yaml, validate_config  # noqa: E402
from src.szu_netlogin.offline_fixture import run_offline_portal_self_test  # noqa: E402
from src.szu_netlogin.rust_core import verify_abi  # noqa: E402

APP_NAME = "SZU Campus Network"
APP_VERSION = "2.0.0"
RELEASE_LABEL = "beta.3"
CONTROL_DISPATCH_ARG = "--szu-netlogin-control"


def run_frozen_self_test() -> int:
    """Exercise bundled data and the Rust protocol engine without a socket."""
    try:
        import keyring  # noqa: F401
        import requests  # noqa: F401

        verify_abi()
        config = _parse_yaml(bundled_path("config.example.yaml").read_text(encoding="utf-8"))
        config["user"]["username"] = "123456"
        validate_config(config)
        fixture_logger = logging.Logger("szu-offline-self-test")
        fixture_logger.addHandler(logging.NullHandler())
        with patch("src.szu_netlogin.dorm_drcom_client.get_logger", return_value=fixture_logger):
            if not run_offline_portal_self_test():
                return 1

        now = [100.0]
        schedule = AutoLoginBackoff((120, 300), 60, clock=lambda: now[0])
        if schedule.consume_if_due():
            return 1
        now[0] = 160.0
        if not schedule.consume_if_due():
            return 1
        schedule.record_failure()
        if schedule.current_interval_seconds != 120:
            return 1
        schedule.record_failure()
        if schedule.current_interval_seconds != 300:
            return 1
        schedule.record_success()
        return 0 if schedule.current_interval_seconds == STATUS_REFRESH_SECONDS else 1
    except Exception:
        return 1


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if args and args[0] in {CONTROL_DISPATCH_ARG, "--control"}:
        from src.szu_netlogin import control

        return control.main(args[1:])

    parser = argparse.ArgumentParser(description=APP_NAME)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--self-test", action="store_true")
    modes.add_argument("--ui-review", "--offline-ui-review", dest="review", action="store_true")
    options = parser.parse_args(args)
    if options.self_test:
        result = run_frozen_self_test()
        if result or os.name != "nt":
            return result
    mode = "self-test" if options.self_test else "review" if options.review else "normal"
    from apps.windows_desktop.webview_host import run_window

    backend = DesktopBackend(f"{APP_VERSION}-{RELEASE_LABEL}", mode=mode)
    try:
        return run_window(backend.request, mode=mode)
    finally:
        backend.close()


if __name__ == "__main__":
    raise SystemExit(main())
