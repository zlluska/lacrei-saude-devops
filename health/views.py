"""Health check endpoints for observability and container readiness."""

import logging

from django.db import connection
from django.http import HttpRequest, JsonResponse
from django.views.decorators.http import require_GET

logger = logging.getLogger(__name__)

SERVICE_NAME = "lacrei-saude-devops-api"


@require_GET
def health_check(request: HttpRequest) -> JsonResponse:
    """Return service and database health status for load balancers and monitoring."""
    try:
        connection.ensure_connection()
    except Exception:
        logger.exception("Health check failed: database connection unavailable")
        return JsonResponse(
            {
                "status": "error",
                "service": SERVICE_NAME,
                "checks": {"database": "unavailable"},
            },
            status=503,
        )

    logger.info("Health check succeeded from %s", request.META.get("REMOTE_ADDR", "unknown"))
    return JsonResponse(
        {
            "status": "ok",
            "service": SERVICE_NAME,
            "checks": {"database": "ok"},
        },
        status=200,
    )
