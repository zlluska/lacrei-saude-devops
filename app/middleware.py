"""HTTP middleware for request correlation, security headers, and JSON access logs."""

import logging
import re
import time
import uuid
from collections.abc import Callable

from django.http import HttpRequest, HttpResponse

from app.logging_utils import (
    extract_client_ip,
    mask_client_ip,
    reset_request_id,
    set_request_id,
)

_REQUEST_ID_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
access_logger = logging.getLogger("app.access")


def _sanitize_request_id(raw_value: str | None) -> str:
    """Return a validated incoming request ID or generate a fresh UUID4 hex."""
    if raw_value:
        candidate = raw_value.strip()
        if _REQUEST_ID_PATTERN.fullmatch(candidate):
            return candidate
    return uuid.uuid4().hex


class RequestCorrelationAndSecurityMiddleware:
    """Bind request IDs, enforce API security headers, and emit JSON access logs."""

    def __init__(self, get_response: Callable[[HttpRequest], HttpResponse]) -> None:
        self.get_response = get_response

    def __call__(self, request: HttpRequest) -> HttpResponse:
        request_id = _sanitize_request_id(request.META.get("HTTP_X_REQUEST_ID"))
        token = set_request_id(request_id)
        request.request_id = request_id  # type: ignore[attr-defined]
        started = time.perf_counter()

        try:
            response = self.get_response(request)
            duration_ms = round((time.perf_counter() - started) * 1000, 2)

            response.headers["X-Request-ID"] = request_id
            response.headers["Cache-Control"] = "no-store"
            response.headers["Content-Security-Policy"] = (
                "default-src 'none'; frame-ancestors 'none'"
            )
            response.headers["Permissions-Policy"] = "geolocation=(), microphone=(), camera=()"

            client_ip_masked = mask_client_ip(extract_client_ip(request.META))
            access_logger.info(
                "HTTP request processed",
                extra={
                    "method": request.method,
                    "path": request.path,
                    "status_code": response.status_code,
                    "duration_ms": duration_ms,
                    "client_ip_masked": client_ip_masked,
                },
            )
            return response
        finally:
            reset_request_id(token)
