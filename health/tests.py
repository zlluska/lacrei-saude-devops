"""Automated tests for health probes, correlation middleware, logging, and settings."""

import importlib.util
import json
import logging
import os
import re
import sys
from pathlib import Path
from unittest.mock import MagicMock, patch

from django.conf import settings
from django.db import OperationalError
from django.test import Client, TestCase, override_settings

from app.logging_utils import (
    StructuredJsonFormatter,
    get_request_id,
    mask_client_ip,
    reset_request_id,
    set_request_id,
)

UUID4_HEX_RE = re.compile(r"^[0-9a-f]{32}$")


def _load_isolated_settings(module_name: str, env_overrides: dict[str, str]):
    """Load app/settings.py in isolation with temporary environment variables."""
    settings_path = Path(__file__).resolve().parent.parent / "app" / "settings.py"
    spec = importlib.util.spec_from_file_location(module_name, settings_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    with patch.dict(os.environ, env_overrides, clear=False):
        spec.loader.exec_module(module)
    return module


class HealthCheckTests(TestCase):
    """Verify root/health endpoints, middleware headers, logging, and settings."""

    def setUp(self) -> None:
        self.client = Client()

    def test_root_status_returns_ok(self) -> None:
        """GET / should return 200 OK with service discovery metadata."""
        response = self.client.get("/")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "service": "lacrei-saude-devops-api",
                "status": "operational",
                "version": settings.APP_VERSION,
                "endpoints": ["/health", "/health/live", "/health/ready"],
            },
        )

    def test_health_endpoint_returns_ok(self) -> None:
        """GET /health should return 200 OK with expected JSON payload."""
        response = self.client.get("/health")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "status": "ok",
                "service": "lacrei-saude-devops-api",
                "version": settings.APP_VERSION,
                "checks": {"database": "ok"},
            },
        )

    def test_health_endpoint_with_trailing_slash_returns_ok(self) -> None:
        """GET /health/ should also return 200 OK with expected JSON payload."""
        response = self.client.get("/health/")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "status": "ok",
                "service": "lacrei-saude-devops-api",
                "version": settings.APP_VERSION,
                "checks": {"database": "ok"},
            },
        )

    def test_health_endpoint_returns_503_on_database_failure(self) -> None:
        """GET /health should return 503 when database connectivity check fails."""
        with patch(
            "health.views.connection.ensure_connection",
            side_effect=OperationalError("db down"),
        ):
            response = self.client.get("/health")

        self.assertEqual(response.status_code, 503)
        self.assertEqual(
            response.json(),
            {
                "status": "error",
                "service": "lacrei-saude-devops-api",
                "version": settings.APP_VERSION,
                "checks": {"database": "unavailable"},
            },
        )

    def test_liveness_endpoint_returns_ok_even_when_db_down(self) -> None:
        """GET /health/live and /health/live/ must succeed without touching the DB."""
        with patch(
            "health.views.connection.ensure_connection",
            side_effect=OperationalError("db down"),
        ) as mock_ensure:
            for path in ("/health/live", "/health/live/"):
                response = self.client.get(path)
                self.assertEqual(response.status_code, 200)
                self.assertEqual(
                    response.json(),
                    {
                        "status": "ok",
                        "service": "lacrei-saude-devops-api",
                        "probe": "liveness",
                        "version": settings.APP_VERSION,
                    },
                )
        mock_ensure.assert_not_called()

    def test_readiness_endpoint_returns_ok_with_latency(self) -> None:
        """GET /health/ready and /health/ready/ should report DB readiness and latency."""
        for path in ("/health/ready", "/health/ready/"):
            response = self.client.get(path)
            self.assertEqual(response.status_code, 200)
            payload = response.json()
            self.assertEqual(payload["status"], "ok")
            self.assertEqual(payload["service"], "lacrei-saude-devops-api")
            self.assertEqual(payload["probe"], "readiness")
            self.assertEqual(payload["version"], settings.APP_VERSION)
            self.assertEqual(payload["checks"], {"database": "ok"})
            self.assertIsInstance(payload["db_latency_ms"], float)
            self.assertGreaterEqual(payload["db_latency_ms"], 0.0)

    def test_readiness_endpoint_returns_503_on_database_failure(self) -> None:
        """GET /health/ready should return 503 when database check fails."""
        with patch(
            "health.views.connection.ensure_connection",
            side_effect=OperationalError("db down"),
        ):
            response = self.client.get("/health/ready")

        self.assertEqual(response.status_code, 503)
        self.assertEqual(
            response.json(),
            {
                "status": "error",
                "service": "lacrei-saude-devops-api",
                "probe": "readiness",
                "version": settings.APP_VERSION,
                "checks": {"database": "unavailable"},
            },
        )

    def test_endpoints_reject_post(self) -> None:
        """POST on GET-only endpoints should return 405 Method Not Allowed."""
        for path in ("/", "/health", "/health/live", "/health/ready"):
            response = self.client.post(path)
            self.assertEqual(response.status_code, 405)

    def test_request_id_generation_echo_and_sanitization(self) -> None:
        """Middleware should generate, echo valid, and replace malformed X-Request-ID."""
        generated = self.client.get("/health/live")
        self.assertRegex(generated.headers.get("X-Request-ID", ""), UUID4_HEX_RE)

        echoed = self.client.get("/health/live", HTTP_X_REQUEST_ID="trace-abc_123.ok")
        self.assertEqual(echoed.headers.get("X-Request-ID"), "trace-abc_123.ok")

        malformed_values = [
            "bad header with spaces",
            "crlf\ninjection",
            "a" * 65,
            "invalid$char!",
        ]
        for bad_value in malformed_values:
            sanitized = self.client.get("/health/live", HTTP_X_REQUEST_ID=bad_value)
            req_id = sanitized.headers.get("X-Request-ID", "")
            self.assertNotEqual(req_id, bad_value)
            self.assertRegex(req_id, UUID4_HEX_RE)

        self.assertEqual(get_request_id(), "")

    def test_security_headers_present(self) -> None:
        """Security and cache hardening headers should be present on HTTP responses."""
        response = self.client.get("/health")
        self.assertEqual(response.headers.get("X-Content-Type-Options"), "nosniff")
        self.assertEqual(response.headers.get("X-Frame-Options"), "DENY")
        self.assertEqual(
            response.headers.get("Referrer-Policy"),
            "strict-origin-when-cross-origin",
        )
        self.assertEqual(response.headers.get("Cache-Control"), "no-store")
        self.assertEqual(
            response.headers.get("Content-Security-Policy"),
            "default-src 'none'; frame-ancestors 'none'",
        )
        self.assertEqual(
            response.headers.get("Permissions-Policy"),
            "geolocation=(), microphone=(), camera=()",
        )

    def test_access_log_outputs_json_without_query_string_and_masks_ip(self) -> None:
        """Access logs must emit single-line JSON without query params and mask client IP."""
        access_logger = logging.getLogger("app.access")
        formatter = StructuredJsonFormatter()
        captured_records: list[str] = []

        class _CaptureHandler(logging.Handler):
            def emit(self, record: logging.LogRecord) -> None:
                captured_records.append(formatter.format(record))

        handler = _CaptureHandler()
        access_logger.addHandler(handler)
        try:
            response = self.client.get(
                "/health/live?cpf=12345678900",
                HTTP_X_FORWARDED_FOR="203.0.113.42, 10.0.0.1",
                HTTP_X_REQUEST_ID="req-access-01",
            )
        finally:
            access_logger.removeHandler(handler)

        self.assertEqual(response.status_code, 200)
        self.assertEqual(len(captured_records), 1)
        raw_line = captured_records[0]
        self.assertNotIn("\n", raw_line)
        self.assertNotIn("12345678900", raw_line)

        payload = json.loads(raw_line)
        self.assertEqual(payload["method"], "GET")
        self.assertEqual(payload["path"], "/health/live")
        self.assertEqual(payload["status_code"], 200)
        self.assertEqual(payload["client_ip_masked"], "203.0.113.xxx")
        self.assertEqual(payload["request_id"], "req-access-01")
        self.assertIsInstance(payload["duration_ms"], float)

    @override_settings(CORS_ALLOWED_ORIGINS=["https://app.lacreisaude.com.br"])
    def test_cors_allowed_and_disallowed_origins(self) -> None:
        """CORS header should be returned only for explicitly allowed origins."""
        allowed_response = self.client.get(
            "/health",
            HTTP_ORIGIN="https://app.lacreisaude.com.br",
        )
        self.assertEqual(
            allowed_response.headers.get("Access-Control-Allow-Origin"),
            "https://app.lacreisaude.com.br",
        )

        disallowed_response = self.client.get(
            "/health",
            HTTP_ORIGIN="https://evil.example.com",
        )
        self.assertIsNone(disallowed_response.headers.get("Access-Control-Allow-Origin"))

    def test_mask_client_ip_ipv4_ipv6_and_invalid(self) -> None:
        """mask_client_ip should mask IPv4/IPv6 tails and handle invalid/empty inputs."""
        self.assertEqual(mask_client_ip("203.0.113.42"), "203.0.113.xxx")
        self.assertEqual(mask_client_ip(" 198.51.100.7 "), "198.51.100.xxx")
        self.assertEqual(mask_client_ip("2001:db8:85a3::8a2e:370:7334"), "2001:0db8:xxxx")
        self.assertEqual(mask_client_ip("::1"), "0000:0000:xxxx")
        self.assertEqual(mask_client_ip(""), "unknown")
        self.assertEqual(mask_client_ip("   "), "unknown")
        self.assertEqual(mask_client_ip("not-an-ip"), "unknown")

    def test_structured_json_formatter_outputs_valid_json_and_exceptions(self) -> None:
        """StructuredJsonFormatter must serialize fields, ContextVar ID, and exceptions."""
        formatter = StructuredJsonFormatter()
        token = set_request_id("fmt-req-99")
        try:
            try:
                raise RuntimeError("boom")
            except RuntimeError:
                exc_info = sys.exc_info()

            record = logging.LogRecord(
                name="health.views",
                level=logging.ERROR,
                pathname=__file__,
                lineno=42,
                msg="Failure %s",
                args=("check",),
                exc_info=exc_info,
            )
            record.client_ip_masked = "203.0.113.xxx"
            formatted = formatter.format(record)
        finally:
            reset_request_id(token)

        self.assertNotIn("\n", formatted)
        parsed = json.loads(formatted)
        self.assertEqual(parsed["level"], "ERROR")
        self.assertEqual(parsed["logger"], "health.views")
        self.assertEqual(parsed["service"], "lacrei-saude-devops-api")
        self.assertEqual(parsed["request_id"], "fmt-req-99")
        self.assertEqual(parsed["message"], "Failure check")
        self.assertEqual(parsed["client_ip_masked"], "203.0.113.xxx")
        self.assertIn("RuntimeError: boom", parsed["exception"])
        self.assertIn("T", parsed["timestamp"])

    def test_missing_secret_key_when_debug_false_raises_value_error(self) -> None:
        """Loading settings with DEBUG=False and empty DJANGO_SECRET_KEY must fail."""
        with self.assertRaises(ValueError):
            _load_isolated_settings(
                "test_isolated_settings",
                {"DJANGO_DEBUG": "False", "DJANGO_SECRET_KEY": ""},
            )

    def test_ecs_metadata_ip_added_to_allowed_hosts(self) -> None:
        """ECS task IP from metadata v4 should be appended to ALLOWED_HOSTS."""
        mock_response = MagicMock()
        mock_response.status = 200
        mock_response.read.return_value = json.dumps(
            {"Networks": [{"IPv4Addresses": ["10.0.1.52"]}]}
        ).encode("utf-8")

        mock_conn = MagicMock()
        mock_conn.getresponse.return_value = mock_response

        with patch("http.client.HTTPConnection", return_value=mock_conn):
            module = _load_isolated_settings(
                "test_ecs_metadata_settings",
                {
                    "DJANGO_DEBUG": "False",
                    "DJANGO_SECRET_KEY": "test-secret-key",
                    "ECS_CONTAINER_METADATA_URI_V4": "http://169.254.170.2/v4/container-1",
                },
            )

        self.assertIn("10.0.1.52", module.ALLOWED_HOSTS)

    def test_ecs_metadata_network_error_falls_back_cleanly(self) -> None:
        """ECS metadata failures should not prevent settings from loading."""
        with (
            patch("http.client.HTTPConnection", side_effect=OSError("timeout")),
            patch("socket.gethostbyname", side_effect=OSError("no dns")),
        ):
            module = _load_isolated_settings(
                "test_ecs_error_settings",
                {
                    "DJANGO_DEBUG": "False",
                    "DJANGO_SECRET_KEY": "test-secret-key",
                    "ECS_CONTAINER_METADATA_URI_V4": "http://169.254.170.2/v4/container-1",
                },
            )

        self.assertIsInstance(module.ALLOWED_HOSTS, list)

    def test_sqlite_path_resolution_and_ssl_redirect_settings(self) -> None:
        """Settings should resolve SQLite path fallbacks and exempt health probes from SSL."""
        module_custom = _load_isolated_settings(
            "test_sqlite_custom",
            {
                "DJANGO_DEBUG": "False",
                "DJANGO_SECRET_KEY": "test-secret-key",
                "DJANGO_SQLITE_PATH": "/custom/db.sqlite3",
                "DJANGO_SECURE_SSL_REDIRECT": "True",
            },
        )
        self.assertEqual(module_custom.DATABASES["default"]["NAME"], "/custom/db.sqlite3")
        self.assertTrue(module_custom.SECURE_SSL_REDIRECT)
        self.assertEqual(
            module_custom.SECURE_REDIRECT_EXEMPT,
            [r"^health(?:/(?:live|ready))?/?$"],
        )

        tmp_dir = os.path.join("/", "tmp")
        shm_dir = os.path.join("/", "dev", "shm")

        with patch("os.access", side_effect=lambda path, _mode: path == shm_dir):
            module_shm = _load_isolated_settings(
                "test_sqlite_shm",
                {
                    "DJANGO_DEBUG": "False",
                    "DJANGO_SECRET_KEY": "test-secret-key",
                    "DJANGO_SQLITE_PATH": "",
                },
            )
        self.assertEqual(
            module_shm.DATABASES["default"]["NAME"],
            os.path.join(shm_dir, "lacrei.sqlite3"),
        )

        with patch("os.access", side_effect=lambda path, _mode: path == tmp_dir):
            module_tmp = _load_isolated_settings(
                "test_sqlite_tmp",
                {
                    "DJANGO_DEBUG": "False",
                    "DJANGO_SECRET_KEY": "test-secret-key",
                    "DJANGO_SQLITE_PATH": "",
                },
            )
        self.assertEqual(
            module_tmp.DATABASES["default"]["NAME"],
            os.path.join(tmp_dir, "lacrei.sqlite3"),
        )

        with patch("os.access", return_value=False):
            module_mem = _load_isolated_settings(
                "test_sqlite_mem",
                {
                    "DJANGO_DEBUG": "False",
                    "DJANGO_SECRET_KEY": "test-secret-key",
                    "DJANGO_SQLITE_PATH": "",
                },
            )
        self.assertEqual(module_mem.DATABASES["default"]["NAME"], ":memory:")
