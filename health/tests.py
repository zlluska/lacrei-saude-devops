"""Automated tests for the health check endpoint and security settings."""

import importlib.util
import os
from pathlib import Path
from unittest.mock import patch

from django.db import OperationalError
from django.test import Client, TestCase, override_settings


class HealthCheckTests(TestCase):
    """Verify /health endpoint behavior, security headers, CORS, and settings."""

    def setUp(self) -> None:
        self.client = Client()

    def test_health_endpoint_returns_ok(self) -> None:
        """GET /health should return 200 OK with expected JSON payload."""
        response = self.client.get("/health")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "status": "ok",
                "service": "lacrei-saude-devops-api",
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
                "checks": {"database": "ok"},
            },
        )

    def test_health_endpoint_rejects_post(self) -> None:
        """POST /health should return 405 Method Not Allowed."""
        response = self.client.post("/health")
        self.assertEqual(response.status_code, 405)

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
                "checks": {"database": "unavailable"},
            },
        )

    def test_security_headers_present(self) -> None:
        """Security headers should be present on HTTP responses."""
        response = self.client.get("/health")
        self.assertEqual(response.headers.get("X-Content-Type-Options"), "nosniff")
        self.assertEqual(response.headers.get("X-Frame-Options"), "DENY")
        self.assertEqual(
            response.headers.get("Referrer-Policy"),
            "strict-origin-when-cross-origin",
        )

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

    def test_missing_secret_key_when_debug_false_raises_value_error(self) -> None:
        """Loading settings with DEBUG=False and empty DJANGO_SECRET_KEY must fail."""
        settings_path = Path(__file__).resolve().parent.parent / "app" / "settings.py"
        spec = importlib.util.spec_from_file_location("test_isolated_settings", settings_path)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)

        with patch.dict(
            os.environ,
            {"DJANGO_DEBUG": "False", "DJANGO_SECRET_KEY": ""},
            clear=False,
        ):
            with self.assertRaises(ValueError):
                spec.loader.exec_module(module)
