"""Health check, liveness, readiness, and root status endpoints."""

import logging
import time

from django.conf import settings
from django.db import connection
from django.http import HttpRequest, JsonResponse
from django.views.decorators.http import require_GET

from app.logging_utils import SERVICE_NAME, extract_client_ip, mask_client_ip

logger = logging.getLogger(__name__)


def _check_db_latency_ms() -> float:
    """Verify database connectivity and return elapsed time in milliseconds."""
    started = time.perf_counter()
    connection.ensure_connection()
    return round((time.perf_counter() - started) * 1000, 2)


def _client_log_extra(request: HttpRequest) -> dict[str, str]:
    """Build masked client IP log context for LGPD compliance."""
    return {"client_ip_masked": mask_client_ip(extract_client_ip(request.META))}


@require_GET
def root_status(request: HttpRequest) -> JsonResponse:
    """Return service discovery metadata and available health probe endpoints."""
    return JsonResponse(
        {
            "service": SERVICE_NAME,
            "status": "operational",
            "version": settings.APP_VERSION,
            "endpoints": ["/health", "/health/live", "/health/ready"],
        },
        status=200,
    )


@require_GET
def health_check(request: HttpRequest) -> JsonResponse:
    """Return service and database health status for load balancers and monitoring."""
    extra = _client_log_extra(request)
    try:
        connection.ensure_connection()
    except Exception:
        logger.exception("Health check failed: database connection unavailable", extra=extra)
        return JsonResponse(
            {
                "status": "error",
                "service": SERVICE_NAME,
                "version": settings.APP_VERSION,
                "checks": {"database": "unavailable"},
            },
            status=503,
        )

    logger.info("Health check succeeded", extra=extra)
    return JsonResponse(
        {
            "status": "ok",
            "service": SERVICE_NAME,
            "version": settings.APP_VERSION,
            "checks": {"database": "ok"},
        },
        status=200,
    )


@require_GET
def liveness_check(request: HttpRequest) -> JsonResponse:
    """Return process liveness status without querying external dependencies."""
    return JsonResponse(
        {
            "status": "ok",
            "service": SERVICE_NAME,
            "probe": "liveness",
            "version": settings.APP_VERSION,
        },
        status=200,
    )


@require_GET
def readiness_check(request: HttpRequest) -> JsonResponse:
    """Return database readiness status and connection latency in milliseconds."""
    extra = _client_log_extra(request)
    try:
        db_latency_ms = _check_db_latency_ms()
    except Exception:
        logger.exception("Readiness check failed: database connection unavailable", extra=extra)
        return JsonResponse(
            {
                "status": "error",
                "service": SERVICE_NAME,
                "probe": "readiness",
                "version": settings.APP_VERSION,
                "checks": {"database": "unavailable"},
            },
            status=503,
        )

    logger.info("Readiness check succeeded", extra=extra)
    return JsonResponse(
        {
            "status": "ok",
            "service": SERVICE_NAME,
            "probe": "readiness",
            "version": settings.APP_VERSION,
            "checks": {"database": "ok"},
            "db_latency_ms": db_latency_ms,
        },
        status=200,
    )
