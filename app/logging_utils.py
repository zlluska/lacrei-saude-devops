"""Structured JSON logging and LGPD-safe IP masking utilities."""

import ipaddress
import json
import logging
import os
from collections.abc import Mapping
from contextvars import ContextVar, Token
from datetime import UTC, datetime
from typing import Any

SERVICE_NAME = "lacrei-saude-devops-api"
_REQUEST_ID_CTX: ContextVar[str] = ContextVar("request_id", default="")

_OPTIONAL_RECORD_FIELDS = (
    "method",
    "path",
    "status_code",
    "duration_ms",
    "client_ip_masked",
)


def get_request_id() -> str:
    """Return the correlation request ID for the current execution context."""
    return _REQUEST_ID_CTX.get()


def set_request_id(request_id: str) -> Token[str]:
    """Bind a correlation request ID to the current execution context."""
    return _REQUEST_ID_CTX.set(request_id)


def reset_request_id(token: Token[str]) -> None:
    """Restore the previous correlation request ID context."""
    _REQUEST_ID_CTX.reset(token)


def extract_client_ip(meta: Mapping[str, Any]) -> str:
    """Extract the client IP from request metadata, preferring X-Forwarded-For."""
    forwarded_for = str(meta.get("HTTP_X_FORWARDED_FOR", "") or "").strip()
    if forwarded_for:
        first_ip = forwarded_for.split(",", 1)[0].strip()
        if first_ip:
            return first_ip
    return str(meta.get("REMOTE_ADDR", "") or "").strip()


def mask_client_ip(ip: str) -> str:
    """Mask IPv4/IPv6 client addresses for LGPD data minimization."""
    if not ip or not isinstance(ip, str):
        return "unknown"

    candidate = ip.strip()
    if not candidate:
        return "unknown"

    try:
        parsed = ipaddress.ip_address(candidate)
    except ValueError:
        return "unknown"

    if isinstance(parsed, ipaddress.IPv4Address):
        octets = str(parsed).split(".")
        return f"{octets[0]}.{octets[1]}.{octets[2]}.xxx"

    hextets = parsed.exploded.split(":")
    return f"{hextets[0]}:{hextets[1]}:xxxx"


class StructuredJsonFormatter(logging.Formatter):
    """Format log records as single-line JSON for CloudWatch Logs Insights."""

    def format(self, record: logging.LogRecord) -> str:
        """Serialize a log record into a single-line JSON payload."""
        timestamp = datetime.fromtimestamp(record.created, tz=UTC).isoformat()
        request_id = getattr(record, "request_id", None) or get_request_id() or "-"

        payload: dict[str, Any] = {
            "timestamp": timestamp,
            "level": record.levelname,
            "logger": record.name,
            "service": SERVICE_NAME,
            "version": os.environ.get("APP_VERSION", "dev"),
            "request_id": request_id,
            "message": record.getMessage(),
        }

        for field in _OPTIONAL_RECORD_FIELDS:
            value = getattr(record, field, None)
            if value is not None:
                payload[field] = value

        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)

        return json.dumps(payload, ensure_ascii=False)
