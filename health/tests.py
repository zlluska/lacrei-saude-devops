"""Automated tests for the health check endpoint."""

from django.test import Client, TestCase


class HealthCheckTests(TestCase):
    """Verify /health endpoint behavior and HTTP method restrictions."""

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
            },
        )

    def test_health_endpoint_with_trailing_slash_returns_ok(self) -> None:
        """GET /health/ should also return 200 OK."""
        response = self.client.get("/health/")
        self.assertEqual(response.status_code, 200)

    def test_health_endpoint_rejects_post(self) -> None:
        """POST /health should return 405 Method Not Allowed."""
        response = self.client.post("/health")
        self.assertEqual(response.status_code, 405)

    def test_security_headers_present(self) -> None:
        """Security headers like X-Content-Type-Options should be set."""
        response = self.client.get("/health")
        self.assertEqual(response.headers.get("X-Content-Type-Options"), "nosniff")
        self.assertEqual(response.headers.get("X-Frame-Options"), "DENY")
