"""Logging helpers that avoid leaking campus-network credentials."""

from __future__ import annotations

import logging
import re
from datetime import datetime, timedelta
from logging.handlers import RotatingFileHandler
from pathlib import Path

from .platform_paths import get_user_log_dir
from .rust_core import RustCoreError, call as core_call


LOG_DIR = get_user_log_dir()
LOG_FILE = LOG_DIR / "netlogin.log"
FALLBACK_LOG_FILE = Path(__file__).resolve().parents[2] / "logs" / "netlogin.log"
LOG_MAX_BYTES = 1_000_000
LOG_BACKUP_COUNT = 7
LOG_RETENTION_DAYS = 7

LOGGER_NAME = "szu_netlogin"
LOG_DATE_PATTERN = re.compile(r"^(\d{4}-\d{2}-\d{2}) ")


class _RedactingFormatter(logging.Formatter):
    """Apply the same identifier filter to every persisted log record."""

    def format(self, record: logging.LogRecord) -> str:
        return redact_sensitive_text(super().format(record))


def redact_sensitive_text(text: object, password: str | None = None) -> str:
    """Return text with credentials, portal URLs, and device IDs masked via Rust core."""
    value = "" if text is None else str(text)
    args: dict[str, object] = {"text": value, "mask": "***"}
    if password:
        args["password"] = password
    try:
        return str(core_call("redact.text", args)["text"])
    except RustCoreError:
        return value.replace(password, "***") if password else value


def get_logger() -> logging.Logger:
    """Create the project logger once and write to the user log file."""
    logger = logging.getLogger(LOGGER_NAME)
    logger.setLevel(logging.INFO)
    logger.propagate = False

    if any(isinstance(handler, logging.FileHandler) for handler in logger.handlers):
        return logger

    if _add_file_handler(logger, LOG_FILE):
        return logger

    if _add_file_handler(logger, FALLBACK_LOG_FILE):
        return logger

    if not any(isinstance(handler, logging.NullHandler) for handler in logger.handlers):
        logger.addHandler(logging.NullHandler())

    return logger


def _add_file_handler(logger: logging.Logger, log_file: Path) -> bool:
    try:
        log_file.parent.mkdir(parents=True, exist_ok=True)
        _trim_old_log_records(log_file)
        file_handler = RotatingFileHandler(
            log_file,
            maxBytes=LOG_MAX_BYTES,
            backupCount=LOG_BACKUP_COUNT,
            encoding="utf-8",
            delay=True,
        )
        if log_file.exists() and log_file.stat().st_size >= LOG_MAX_BYTES:
            file_handler.doRollover()
    except OSError:
        return False

    file_handler.setFormatter(
        _RedactingFormatter("%(asctime)s [%(levelname)s] %(message)s")
    )
    logger.addHandler(file_handler)
    return True


def _trim_old_log_records(log_file: Path) -> None:
    if not log_file.exists():
        return

    cutoff_date = (datetime.now() - timedelta(days=LOG_RETENTION_DAYS)).date()
    keep_record = False
    changed = False
    kept_lines: list[str] = []

    try:
        with log_file.open("r", encoding="utf-8", errors="replace") as source:
            for line in source:
                match = LOG_DATE_PATTERN.match(line)
                if match:
                    try:
                        record_date = datetime.strptime(
                            match.group(1),
                            "%Y-%m-%d",
                        ).date()
                    except ValueError:
                        record_date = None

                    if record_date is not None:
                        keep_record = record_date >= cutoff_date

                if keep_record:
                    kept_lines.append(line)
                else:
                    changed = True
    except OSError:
        return

    if not changed:
        return

    try:
        with log_file.open("w", encoding="utf-8") as target:
            target.writelines(kept_lines)
    except OSError:
        return
