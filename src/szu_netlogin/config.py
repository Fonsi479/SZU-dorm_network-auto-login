"""Configuration loading for the dorm Dr.COM login flow."""

from __future__ import annotations

import ast
import ipaddress
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, NamedTuple
from urllib.parse import SplitResult, urlsplit

from .platform_paths import get_default_app_project_root


SOURCE_PROJECT_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_APP_PROJECT_ROOT = get_default_app_project_root()
PROJECT_HOME_ENV = "SZU_NETLOGIN_HOME"
PROVIDER_IDS = ("dorm", "teaching")
_CREDENTIAL_REF_RE = re.compile(r"[A-Za-z0-9._:-]{1,160}")


def get_project_root() -> Path:
    configured_home = os.environ.get(PROJECT_HOME_ENV)
    if configured_home:
        return Path(configured_home).expanduser().resolve()

    if getattr(sys, "frozen", False):
        return DEFAULT_APP_PROJECT_ROOT

    return SOURCE_PROJECT_ROOT


def _find_project_root_from_executable() -> Path | None:
    executable = Path(sys.executable).resolve()
    for candidate in executable.parents:
        if (candidate / "src" / "szu_netlogin" / "config.py").exists():
            return candidate
    return None


PROJECT_ROOT = get_project_root()
DEFAULT_CONFIG_PATH = PROJECT_ROOT / "config.yaml"


class ConfigError(ValueError):
    """Raised when config.yaml is missing or not usable."""


DEFAULT_DORM_GATEWAY_PORT = 801
DEFAULT_DORM_GATEWAY_HOSTS = ("172.30.255.42",)
_FORBIDDEN_URL_ESCAPES = re.compile(r"%(?:2f|2F|5c|5C|2e|2E)")
_PORTAL_ENDPOINT_PATHS = {
    "login_url": ("/eportal/portal/login",),
    "logout_url": ("/eportal/portal/logout",),
    "logout_page_url": ("/a79.htm",),
    "unbind_url": ("/eportal/portal/mac/unbind",),
    "err_code_url": ("/eportal/portal/err_code",),
    "portal_api_url": ("/eportal/portal/",),
    "status_url": ("/drcom/chkstatus",),
}
_PORT_80_OR_801_FIELDS = frozenset({"logout_page_url", "status_url"})


def normalize_gateway_host(value: str) -> str:
    """Return one unambiguous gateway host representation or raise."""
    raw = str(value).strip()
    if not raw or "@" in raw or "%" in raw or raw.endswith("."):
        raise ConfigError("network.dorm_gateway_hosts 含有不安全主机名。")
    if raw.startswith("[") or raw.endswith("]"):
        raw = raw.strip("[]")
    try:
        return ipaddress.ip_address(raw).compressed
    except ValueError:
        if any(char.isspace() or ord(char) < 0x20 for char in raw):
            raise ConfigError("network.dorm_gateway_hosts 含有不安全主机名。") from None
        try:
            normalized = raw.encode("idna").decode("ascii").lower()
        except UnicodeError:
            raise ConfigError("network.dorm_gateway_hosts 含有不安全主机名。") from None
        if not normalized or "/" in normalized or ":" in normalized:
            raise ConfigError("network.dorm_gateway_hosts 含有不安全主机名。")
        return normalized


def gateway_hosts(config: dict[str, Any] | None) -> tuple[str, ...]:
    network = (config or {}).get("network") or {}
    values = network.get("dorm_gateway_hosts") or DEFAULT_DORM_GATEWAY_HOSTS
    if isinstance(values, str):
        values = [values]
    normalized = tuple(normalize_gateway_host(str(value)) for value in values)
    # The config is untrusted input.  It may select among built-in aliases,
    # but it must not be able to authorize a new host together with a new URL.
    trusted = {normalize_gateway_host(value) for value in DEFAULT_DORM_GATEWAY_HOSTS}
    if not normalized or not set(normalized).issubset(trusted):
        raise ConfigError("network.dorm_gateway_hosts 必须匹配内建宿舍网关主机。")
    return normalized


def validate_portal_endpoint(
    config: dict[str, Any] | None,
    value: str,
    field_name: str,
    *,
    expected_origin: tuple[str, str, int] | None = None,
) -> SplitResult:
    """Validate a portal URL against the configured gateway origin.

    Portal endpoints carry account credentials in query parameters, so their
    authority, scheme, port and path must be explicit and stable.  Redirects
    are rejected separately by the HTTP caller; this function only validates
    configuration and derived endpoint URLs.
    """
    raw = str(value).strip()
    try:
        parsed = urlsplit(raw)
        port = parsed.port
    except ValueError:
        raise ConfigError(f"auth.{field_name} 地址格式不安全。") from None

    # ``SplitResult.port`` normalizes ``:0801`` to ``801``.  Keep the
    # authority spelling canonical as well, otherwise an alternate textual
    # authority can bypass config reviews and fixture allowlists.
    authority_port = ""
    if parsed.hostname and ":" in parsed.hostname:
        if parsed.netloc.startswith("["):
            close_bracket = parsed.netloc.rfind("]")
            authority_port = parsed.netloc[close_bracket + 1 :]
    else:
        colon = parsed.netloc.rfind(":")
        if colon >= 0:
            authority_port = parsed.netloc[colon:]
    canonical_port = f":{DEFAULT_DORM_GATEWAY_PORT}"
    if field_name in _PORT_80_OR_801_FIELDS:
        valid_port = (port is None and authority_port == "") or (
            port == DEFAULT_DORM_GATEWAY_PORT and authority_port == canonical_port
        )
    else:
        valid_port = port == DEFAULT_DORM_GATEWAY_PORT and authority_port == canonical_port

    if (
        parsed.scheme.lower() != "http"
        or not parsed.netloc
        or parsed.username is not None
        or parsed.password is not None
        or "@" in parsed.netloc
        or parsed.query
        or parsed.fragment
        or not valid_port
        or field_name not in _PORTAL_ENDPOINT_PATHS
        or parsed.path not in _PORTAL_ENDPOINT_PATHS[field_name]
        or not parsed.path.startswith("/")
        or not parsed.path
        or "//" in parsed.path
        or _FORBIDDEN_URL_ESCAPES.search(parsed.path)
        or any(component in {".", ".."} for component in parsed.path.split("/"))
    ):
        raise ConfigError(f"auth.{field_name} 地址必须是无用户信息的网关 HTTP 地址。")

    try:
        host = normalize_gateway_host(parsed.hostname or "")
    except ConfigError as exc:
        raise ConfigError(f"auth.{field_name} 地址主机不安全。") from exc
    if host not in gateway_hosts(config):
        raise ConfigError(f"auth.{field_name} 地址必须绑定已配置的宿舍网关主机。")

    if expected_origin is not None:
        if field_name in _PORT_80_OR_801_FIELDS:
            if (parsed.scheme.lower(), host) != (expected_origin[0], expected_origin[1]):
                raise ConfigError(f"auth.{field_name} 地址不得跨主机或协议。")
        elif (parsed.scheme.lower(), host, port) != expected_origin:
            raise ConfigError(f"auth.{field_name} 地址不得跨主机、端口或协议。")
    return parsed


def validate_portal_urls(config: dict[str, Any]) -> None:
    auth = _section(config, "auth")
    login = validate_portal_endpoint(config, str(auth["login_url"]), "login_url")
    login_origin = (login.scheme.lower(), normalize_gateway_host(login.hostname or ""), login.port or 0)
    for field_name in ("logout_url", "logout_page_url", "unbind_url"):
        value = str(auth.get(field_name) or "").strip()
        if value:
            validate_portal_endpoint(
                config,
                value,
                field_name,
                expected_origin=login_origin,
            )


def load_config(path: str | Path | None = None) -> dict[str, Any]:
    config_path = Path(path) if path else DEFAULT_CONFIG_PATH
    if not config_path.exists():
        raise ConfigError(
            f"找不到配置文件：{config_path}。请先运行 cp config.example.yaml config.yaml"
        )

    try:
        text = config_path.read_text(encoding="utf-8")
        data = _parse_yaml(text)
        validate_config(data)
    except ConfigError:
        raise
    except (OSError, UnicodeError) as exc:
        raise ConfigError(f"无法读取配置文件 {config_path}：{exc}") from exc
    except Exception as exc:
        raise ConfigError(f"配置文件 {config_path} 格式不正确：{exc}") from exc
    return data


def validate_config(config: dict[str, Any]) -> None:
    auth = _section(config, "auth")
    user = _section(config, "user")
    network = _section(config, "network")
    security = _section(config, "security")

    if auth.get("type") != "dorm_drcom":
        raise ConfigError("auth.type 必须是 dorm_drcom。")

    required_auth = (
        "login_url",
        "callback",
        "login_method",
        "account_prefix",
        "timeout_seconds",
    )
    for key in required_auth:
        if auth.get(key) in (None, ""):
            raise ConfigError(f"auth.{key} 不能为空。")

    try:
        timeout_seconds = float(auth["timeout_seconds"])
    except (TypeError, ValueError):
        raise ConfigError("auth.timeout_seconds 必须是正数。") from None
    if isinstance(auth["timeout_seconds"], bool) or timeout_seconds <= 0 or not timeout_seconds.is_integer():
        raise ConfigError("auth.timeout_seconds 必须是正整数。")

    dorm_provider = provider_configuration(config, "dorm")
    teaching_provider = provider_configuration(config, "teaching")
    placeholder_values = (None, "", "你的校园卡号，不要写密码")
    has_teaching_only_account = (
        not dorm_provider["enabled"]
        and teaching_provider["enabled"]
        and teaching_provider["account_label"] not in placeholder_values
    )
    if user.get("username") in placeholder_values and not has_teaching_only_account:
        raise ConfigError("请在 config.yaml 的 user.username 填写校园卡号。")

    if not isinstance(network.get("test_urls"), list) or not network["test_urls"]:
        raise ConfigError("network.test_urls 至少需要填写一个检测网址。")

    for key in ("dorm_gateway_hosts", "campus_wifi_names", "campus_source_networks"):
        value = network.get(key)
        if value is not None and not isinstance(value, list):
            raise ConfigError(f"network.{key} 必须是列表。")
    for value in network.get("campus_source_networks") or ["172.16.0.0/12"]:
        try:
            ipaddress.ip_network(str(value), strict=False)
        except ValueError:
            raise ConfigError("network.campus_source_networks 必须是有效 CIDR 网段列表。") from None

    # Validate the portal authority only after network gateway values have
    # been type-checked; the same policy is reused by the client at runtime.
    validate_portal_urls(config)

    password_source = str(security.get("password_source", "env"))
    if password_source not in ("env", "keychain", "private_file"):
        raise ConfigError("security.password_source 只支持 env、keychain、private_file。")

    if password_source == "env" and not security.get("password_env_name"):
        raise ConfigError("security.password_env_name 不能为空。")

    if password_source == "keychain" and not security.get("keychain_service"):
        raise ConfigError("security.keychain_service 不能为空。")

    if password_source == "private_file" and not security.get("password_file"):
        raise ConfigError("security.password_file 不能为空。")

    if os.name == "nt" and password_source != "keychain":
        raise ConfigError("Windows 只允许 Credential Manager/keychain 密码来源。")

    general = config.get("general")
    if general is not None:
        if not isinstance(general, dict):
            raise ConfigError("general 必须是配置段。")
        for key in ("autoDetect", "connectivityProbe", "launchAtLogin", "paused"):
            if key in general and not isinstance(general[key], bool):
                raise ConfigError(f"general.{key} 必须是布尔值。")

    providers = config.get("providers")
    if providers is not None:
        if not isinstance(providers, dict):
            raise ConfigError("providers 必须是配置段。")
        for provider_id in PROVIDER_IDS:
            provider = providers.get(provider_id)
            if not isinstance(provider, dict):
                raise ConfigError(f"providers.{provider_id} 必须是配置段。")
            if not isinstance(provider.get("enabled"), bool):
                raise ConfigError(f"providers.{provider_id}.enabled 必须是布尔值。")
            account = str(provider.get("accountLabel") or "")
            if len(account) > 128:
                raise ConfigError(f"providers.{provider_id}.accountLabel 过长。")
            credential_ref = str(provider.get("credentialRef") or "")
            if not _CREDENTIAL_REF_RE.fullmatch(credential_ref):
                raise ConfigError(f"providers.{provider_id}.credentialRef 格式无效。")
        teaching = providers["teaching"]
        suffix_mode = str(teaching.get("accountSuffixMode") or "auto")
        if suffix_mode not in {"auto", "none", "hlw", "xyw", "custom"}:
            raise ConfigError("providers.teaching.account_suffix_mode 无效。")
        if len(str(teaching.get("customSuffix") or "")) > 32:
            raise ConfigError("providers.teaching.customSuffix 过长。")

    portal_host = str(network.get("portalHost") or "net.szu.edu.cn")
    if portal_host != "net.szu.edu.cn":
        raise ConfigError("network.portal_host 必须是 net.szu.edu.cn。")


def provider_configuration(config: dict[str, Any], provider_id: str) -> dict[str, Any]:
    if provider_id not in PROVIDER_IDS:
        raise ConfigError("provider 必须是 dorm 或 teaching。")
    providers = config.get("providers") or {}
    configured = providers.get(provider_id) or {}
    legacy_user = str((config.get("user") or {}).get("username") or "").strip()
    account = str(configured.get("accountLabel") or "").strip()
    if not account or account == "你的校园卡号，不要写密码":
        account = legacy_user
    security = config.get("security") or {}
    default_ref = str(security.get("keychain_account") or account or f"provider:{provider_id}")
    return {
        "enabled": bool(configured.get("enabled", provider_id == "dorm")),
        "account_label": account,
        "credential_ref": str(configured.get("credentialRef") or default_ref),
        "account_suffix_mode": str(configured.get("accountSuffixMode") or "auto"),
        "custom_suffix": str(configured.get("customSuffix") or ""),
    }


def teaching_account(config: dict[str, Any]) -> str:
    provider = provider_configuration(config, "teaching")
    account = provider["account_label"]
    mode = provider["account_suffix_mode"]
    if not account or "@" in account or mode in {"auto", "none"}:
        return account
    suffix = provider["custom_suffix"] if mode == "custom" else mode
    suffix = suffix.strip().lstrip("@")
    return f"{account}@{suffix}" if suffix else account


def get_password_env_name(config: dict[str, Any]) -> str:
    return str(config["security"].get("password_env_name") or "SZU_NET_PASSWORD")


def get_password(config: dict[str, Any]) -> str:
    security = config["security"]
    password_source = str(security.get("password_source", "env"))

    if password_source == "env":
        return os.environ.get(get_password_env_name(config), "")

    if password_source == "keychain":
        return _get_keychain_password(config)

    if password_source == "private_file":
        return _get_private_file_password(config)

    return ""


def describe_password_source(config: dict[str, Any]) -> str:
    security = config["security"]
    password_source = str(security.get("password_source", "env"))
    if password_source == "env":
        return f"环境变量 {get_password_env_name(config)}"
    if password_source == "keychain":
        return f"系统凭据库服务 {security.get('keychain_service')}"
    if password_source == "private_file":
        return f"私有密码文件 {security.get('password_file')}"
    return password_source


def _section(config: dict[str, Any], name: str) -> dict[str, Any]:
    section = config.get(name)
    if not isinstance(section, dict):
        raise ConfigError(f"config.yaml 缺少 {name} 配置段。")
    return section


def _get_keychain_password(config: dict[str, Any]) -> str:
    service, account = _get_keychain_target(config)

    if sys.platform == "darwin":
        return _get_macos_keychain_password(service, account)

    try:
        password = _load_keyring().get_password(service, account) or ""
    except Exception:
        password = ""
    return password


def _get_macos_keychain_password(service: str, account: str) -> str:
    try:
        result = subprocess.run(
            [
                "/usr/bin/security",
                "find-generic-password",
                "-s",
                service,
                "-a",
                account,
                "-w",
            ],
            check=False,
            capture_output=True,
            text=True,
            timeout=8,
        )
    except (OSError, subprocess.SubprocessError):
        return ""

    if result.returncode != 0:
        return ""
    return result.stdout.strip()


def _get_keychain_target(config: dict[str, Any]) -> tuple[str, str]:
    security = config["security"]
    user = config["user"]
    service = str(security["keychain_service"])
    account = str(security.get("keychain_account") or user["username"])
    return service, account


def _load_keyring():
    import keyring  # type: ignore[import-not-found]

    return keyring


def _get_private_file_password(config: dict[str, Any]) -> str:
    password_file = Path(str(config["security"]["password_file"])).expanduser()
    if not password_file.exists():
        return ""

    text = password_file.read_text(encoding="utf-8").strip()
    if not text:
        return ""

    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or ":" not in stripped:
            continue
        key, value = stripped.split(":", 1)
        if key.strip() == "password":
            return _strip_quotes(value.strip())

    return text.splitlines()[0].strip()


def _strip_quotes(value: str) -> str:
    if len(value) >= 2 and value[0] in ("'", '"') and value[-1] == value[0]:
        try:
            return ast.literal_eval(value)
        except Exception:
            return value[1:-1]
    return value


def _parse_yaml(text: str) -> dict[str, Any]:
    try:
        import yaml  # type: ignore[import-not-found]
    except Exception:
        return _parse_simple_yaml(text)

    try:
        loaded = yaml.safe_load(text)
    except Exception as exc:
        raise ConfigError(f"config.yaml YAML 格式不正确：{exc}") from exc
    if not isinstance(loaded, dict):
        raise ConfigError("config.yaml 内容格式不正确。")
    return loaded


class _YamlLine(NamedTuple):
    line_number: int
    indent: int
    text: str


def _parse_simple_yaml(text: str) -> dict[str, Any]:
    lines = _prepare_yaml_lines(text)
    data: dict[str, Any] = {}
    stack: list[tuple[int, Any]] = [(-1, data)]

    for index, line in enumerate(lines):
        while len(stack) > 1 and line.indent <= stack[-1][0]:
            stack.pop()

        parent = stack[-1][1]
        if line.text.startswith("- "):
            if not isinstance(parent, list):
                raise ConfigError(f"config.yaml 第 {line.line_number} 行列表格式不正确。")

            item_text = line.text[2:].strip()
            if not item_text:
                child = _new_nested_container(lines, index, line.indent)
                parent.append(child)
                if isinstance(child, (dict, list)):
                    stack.append((line.indent, child))
                continue

            mapping = _try_split_key_value(item_text, line.line_number)
            if mapping is None:
                parent.append(_parse_scalar(item_text))
                continue

            key, value = mapping
            item: dict[str, Any] = {}
            parent.append(item)
            if value:
                item[key] = _parse_scalar(value)
                stack.append((line.indent, item))
                continue

            child = _new_nested_container(lines, index, line.indent)
            item[key] = child
            stack.append((line.indent, item))
            if isinstance(child, (dict, list)):
                stack.append((line.indent + 1, child))
            continue

        if not isinstance(parent, dict):
            raise ConfigError(f"config.yaml 第 {line.line_number} 行格式不正确。")

        key, value = _split_key_value(line.text, line.line_number)
        if not key:
            raise ConfigError(f"config.yaml 第 {line.line_number} 行缺少配置键。")

        if value:
            parent[key] = _parse_scalar(value)
            continue

        child = _new_nested_container(lines, index, line.indent)
        parent[key] = child
        if isinstance(child, (dict, list)):
            stack.append((line.indent, child))

    return data


def _prepare_yaml_lines(text: str) -> list[_YamlLine]:
    lines: list[_YamlLine] = []
    raw_lines = text.splitlines()
    index = 0
    while index < len(raw_lines):
        line_number = index + 1
        raw_line = raw_lines[index]
        leading = raw_line[: len(raw_line) - len(raw_line.lstrip(" \t"))]
        if "\t" in leading:
            raise ConfigError(f"config.yaml 第 {line_number} 行缩进不能使用 Tab。")

        without_comment = _strip_inline_comment(raw_line)
        if not without_comment.strip():
            index += 1
            continue

        indent = len(without_comment) - len(without_comment.lstrip(" "))
        stripped = without_comment.strip()
        block_marker = _block_scalar_marker(stripped)
        if block_marker:
            value, index = _consume_block_scalar(raw_lines, index, indent, block_marker)
            split_at = _find_mapping_colon(stripped)
            key = stripped[:split_at].strip()
            encoded_value = json.dumps(value, ensure_ascii=False)
            lines.append(_YamlLine(line_number, indent, f"{key}: {encoded_value}"))
            continue

        lines.append(_YamlLine(line_number, indent, stripped))
        index += 1
    return lines


def _block_scalar_marker(line: str) -> str:
    split_at = _find_mapping_colon(line)
    if split_at < 0:
        return ""

    value = line[split_at + 1 :].strip()
    if not value or value[0] not in ("|", ">"):
        return ""
    if any(char not in "+-0123456789" for char in value[1:]):
        return ""
    return value[0]


def _consume_block_scalar(
    raw_lines: list[str],
    current_index: int,
    current_indent: int,
    marker: str,
) -> tuple[str, int]:
    content: list[str] = []
    block_indent: int | None = None
    index = current_index + 1

    while index < len(raw_lines):
        raw_line = raw_lines[index]
        leading = raw_line[: len(raw_line) - len(raw_line.lstrip(" \t"))]
        if "\t" in leading:
            raise ConfigError(f"config.yaml 第 {index + 1} 行缩进不能使用 Tab。")

        if not raw_line.strip():
            if block_indent is not None:
                content.append("")
            index += 1
            continue

        indent = len(raw_line) - len(raw_line.lstrip(" "))
        if indent <= current_indent:
            break

        if block_indent is None:
            block_indent = indent
        content.append(raw_line[block_indent:].rstrip())
        index += 1

    if marker == "|":
        return "\n".join(content), index
    return _fold_block_scalar(content), index


def _fold_block_scalar(lines: list[str]) -> str:
    paragraphs: list[str] = []
    current: list[str] = []

    for line in lines:
        if line:
            current.append(line.strip())
            continue

        if current:
            paragraphs.append(" ".join(current))
            current = []
        paragraphs.append("")

    if current:
        paragraphs.append(" ".join(current))
    return "\n".join(paragraphs)


def _strip_inline_comment(line: str) -> str:
    quote: str | None = None
    escaped = False

    for index, char in enumerate(line):
        if quote:
            if quote == '"' and char == "\\" and not escaped:
                escaped = True
                continue
            if char == quote and not escaped:
                quote = None
            escaped = False
            continue

        if char in ("'", '"'):
            quote = char
            continue

        if char == "#" and (index == 0 or line[index - 1].isspace()):
            return line[:index].rstrip()

    return line.rstrip()


def _new_nested_container(
    lines: list[_YamlLine],
    current_index: int,
    current_indent: int,
) -> Any:
    if current_index + 1 >= len(lines):
        return None

    next_line = lines[current_index + 1]
    if next_line.indent <= current_indent:
        return None
    if next_line.text.startswith("- "):
        return []
    return {}


def _split_key_value(line: str, line_number: int) -> tuple[str, str]:
    split_at = _find_mapping_colon(line)
    if split_at < 0:
        raise ConfigError(f"config.yaml 第 {line_number} 行缺少冒号。")
    key, value = line[:split_at], line[split_at + 1 :]
    if key.strip() == "<<":
        raise ConfigError(_unsupported_yaml_feature_message())
    return key.strip(), value.strip()


def _try_split_key_value(line: str, line_number: int) -> tuple[str, str] | None:
    split_at = _find_mapping_colon(line)
    if split_at < 0:
        return None
    key, value = line[:split_at].strip(), line[split_at + 1 :].strip()
    if not key:
        raise ConfigError(f"config.yaml 第 {line_number} 行缺少配置键。")
    if key == "<<":
        raise ConfigError(_unsupported_yaml_feature_message())
    return key, value


def _find_mapping_colon(line: str) -> int:
    quote: str | None = None
    escaped = False
    bracket_depth = 0
    brace_depth = 0

    for index, char in enumerate(line):
        if quote:
            if quote == '"' and char == "\\" and not escaped:
                escaped = True
                continue
            if char == quote and not escaped:
                quote = None
            escaped = False
            continue

        if char in ("'", '"'):
            quote = char
            continue
        if char == "[":
            bracket_depth += 1
            continue
        if char == "]" and bracket_depth:
            bracket_depth -= 1
            continue
        if char == "{":
            brace_depth += 1
            continue
        if char == "}" and brace_depth:
            brace_depth -= 1
            continue
        if char == ":" and bracket_depth == 0 and brace_depth == 0:
            if index + 1 == len(line) or line[index + 1].isspace():
                return index

    return -1


def _parse_scalar(value: str) -> Any:
    if not value:
        return ""

    if value.startswith(("&", "*")):
        raise ConfigError(_unsupported_yaml_feature_message())

    if value.startswith("[") and value.endswith("]"):
        inner = value[1:-1].strip()
        if not inner:
            return []
        return [_parse_scalar(item.strip()) for item in _split_inline_items(inner)]

    if value.startswith("{") and value.endswith("}"):
        inner = value[1:-1].strip()
        if not inner:
            return {}
        parsed: dict[Any, Any] = {}
        for item in _split_inline_items(inner):
            key, item_value = _split_key_value(item.strip(), 0)
            parsed[_parse_inline_key(key)] = _parse_scalar(item_value)
        return parsed

    if value[0] == "'" and value[-1:] == "'":
        # YAML single quotes escape a quote by doubling it; Python literals do not.
        return value[1:-1].replace("''", "'")

    if value[0] == '"' and value[-1:] == '"':
        try:
            return ast.literal_eval(value)
        except Exception:
            return value[1:-1]

    lower = value.lower()
    if lower == "true":
        return True
    if lower == "false":
        return False
    if lower == "null":
        return None

    try:
        return int(value)
    except ValueError:
        try:
            return float(value)
        except ValueError:
            return value


def _split_inline_items(value: str) -> list[str]:
    items: list[str] = []
    start = 0
    quote: str | None = None
    escaped = False
    bracket_depth = 0
    brace_depth = 0

    for index, char in enumerate(value):
        if quote:
            if quote == '"' and char == "\\" and not escaped:
                escaped = True
                continue
            if char == quote and not escaped:
                quote = None
            escaped = False
            continue

        if char in ("'", '"'):
            quote = char
            continue
        if char == "[":
            bracket_depth += 1
            continue
        if char == "]" and bracket_depth:
            bracket_depth -= 1
            continue
        if char == "{":
            brace_depth += 1
            continue
        if char == "}" and brace_depth:
            brace_depth -= 1
            continue
        if char == "," and bracket_depth == 0 and brace_depth == 0:
            items.append(value[start:index].strip())
            start = index + 1

    items.append(value[start:].strip())
    return [item for item in items if item]


def _parse_inline_key(value: str) -> Any:
    stripped = value.strip()
    if stripped == "<<":
        raise ConfigError(_unsupported_yaml_feature_message())
    if stripped and stripped[0] in ("'", '"') and stripped[-1:] == stripped[0]:
        return _parse_scalar(stripped)
    return stripped


def _unsupported_yaml_feature_message() -> str:
    return "内置 YAML 解析器不支持 YAML 锚点、别名或 merge key；请安装 PyYAML，或改用简单配置。"
