"""Health check endpoints for observability and container readiness."""

import logging

from django.http import HttpRequest, JsonResponse
from django.views.decorators.http import require_GET

logger = logging.getLogger(__name__)


@require_GET
def health_check(request: HttpRequest) -> JsonResponse:
    """Return service health status for load balancers and monitoring."""
    logger.info("Health check requested from %s", request.META.get("REMOTE_ADDR", "unknown"))
    return JsonResponse(
        {
            "status": "ok",
            "service": "lacrei-saude-devops-api",
        },
        status=200,
    )
