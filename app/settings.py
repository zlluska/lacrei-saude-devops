"""Django settings for the Lacrei Saude DevOps challenge API."""

import http.client
import json
import os
import socket
from pathlib import Path
from urllib.parse import urlsplit

BASE_DIR = Path(__file__).resolve().parent.parent


def _get_bool_env(name: str, default: bool = False) -> bool:
    """Parse boolean environment variables safely."""
    value = os.environ.get(name)
    if value is None:
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _get_list_env(name: str, default: str = "") -> list[str]:
    """Parse comma-separated list environment variables."""
    raw = os.environ.get(name, default)
    return [item.strip() for item in raw.split(",") if item.strip()]


DEBUG = _get_bool_env("DJANGO_DEBUG", default=False)
APP_VERSION = os.environ.get("APP_VERSION", "dev")

SECRET_KEY = os.environ.get("DJANGO_SECRET_KEY", "")
if not SECRET_KEY:
    if DEBUG:
        SECRET_KEY = "dev-only-insecure-key-change-in-production"
    else:
        raise ValueError("DJANGO_SECRET_KEY environment variable must be set when DEBUG is False.")


def _get_ecs_task_ips() -> list[str]:
    """Discover the container's private VPC IP on ECS Fargate for ALB health checks."""
    ips: list[str] = []
    metadata_uri = os.environ.get("ECS_CONTAINER_METADATA_URI_V4", "").strip()
    if metadata_uri:
        parsed = urlsplit(metadata_uri)
        if parsed.scheme == "http" and parsed.netloc:
            conn: http.client.HTTPConnection | None = None
            try:
                conn = http.client.HTTPConnection(parsed.netloc, timeout=1)
                conn.request("GET", parsed.path or "/")
                resp = conn.getresponse()
                if resp.status == 200:
                    payload = json.loads(resp.read().decode("utf-8"))
                    for net in payload.get("Networks", []):
                        for addr in net.get("IPv4Addresses", []):
                            if addr and addr not in ips:
                                ips.append(addr)
            except (OSError, ValueError, http.client.HTTPException):
                ips = list(ips)
            finally:
                if conn is not None:
                    conn.close()

    try:
        host_ip = socket.gethostbyname(socket.gethostname())
        if host_ip and not host_ip.startswith("127.") and host_ip not in ips:
            ips.append(host_ip)
    except OSError:
        return ips

    return ips


ALLOWED_HOSTS = _get_list_env("DJANGO_ALLOWED_HOSTS", "localhost,127.0.0.1")
for _ecs_ip in _get_ecs_task_ips():
    if _ecs_ip not in ALLOWED_HOSTS:
        ALLOWED_HOSTS.append(_ecs_ip)

INSTALLED_APPS = [
    "django.contrib.contenttypes",
    "django.contrib.auth",
    "corsheaders",
    "health",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "app.middleware.RequestCorrelationAndSecurityMiddleware",
    "corsheaders.middleware.CorsMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]

ROOT_URLCONF = "app.urls"

TEMPLATES = []

WSGI_APPLICATION = "app.wsgi.application"


def _resolve_sqlite_path(debug: bool) -> str:
    """Resolve SQLite database path supporting read-only root filesystems."""
    custom_path = os.environ.get("DJANGO_SQLITE_PATH", "").strip()
    if custom_path:
        return custom_path
    if debug:
        return str(BASE_DIR / "db.sqlite3")
    if os.access("/dev/shm", os.W_OK):  # nosec B108
        return "/dev/shm/lacrei.sqlite3"  # nosec B108
    if os.access("/tmp", os.W_OK):  # nosec B108
        return "/tmp/lacrei.sqlite3"  # nosec B108
    return ":memory:"


DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.sqlite3",
        "NAME": _resolve_sqlite_path(DEBUG),
    }
}

LANGUAGE_CODE = "pt-br"
TIME_ZONE = "America/Sao_Paulo"
USE_I18N = True
USE_TZ = True

DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"

# CORS configuration (restrictive by default; configure via env var)
CORS_ALLOW_ALL_ORIGINS = False
CORS_ALLOW_CREDENTIALS = False
CORS_ALLOWED_ORIGINS = _get_list_env("CORS_ALLOWED_ORIGINS", "")

# Security headers for production
SECURE_CONTENT_TYPE_NOSNIFF = True
X_FRAME_OPTIONS = "DENY"
SECURE_REFERRER_POLICY = "strict-origin-when-cross-origin"
if not DEBUG:
    SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
    SESSION_COOKIE_SECURE = True
    CSRF_COOKIE_SECURE = True
    SECURE_SSL_REDIRECT = _get_bool_env("DJANGO_SECURE_SSL_REDIRECT", default=False)
    SECURE_REDIRECT_EXEMPT = [r"^health(?:/(?:live|ready))?/?$"]
    if SECURE_SSL_REDIRECT:
        SECURE_HSTS_SECONDS = int(os.environ.get("DJANGO_SECURE_HSTS_SECONDS", "31536000"))
        SECURE_HSTS_INCLUDE_SUBDOMAINS = True

# Observability: send structured JSON logs to stdout/stderr for container capture
LOG_LEVEL = os.environ.get("LOG_LEVEL", "INFO").upper()
LOGGING = {
    "version": 1,
    "disable_existing_loggers": False,
    "formatters": {
        "json": {
            "()": "app.logging_utils.StructuredJsonFormatter",
        },
    },
    "handlers": {
        "console": {
            "class": "logging.StreamHandler",
            "formatter": "json",
        },
    },
    "root": {
        "handlers": ["console"],
        "level": LOG_LEVEL,
    },
    "loggers": {
        "django": {
            "handlers": ["console"],
            "level": LOG_LEVEL,
            "propagate": False,
        },
        "health": {
            "handlers": ["console"],
            "level": LOG_LEVEL,
            "propagate": False,
        },
        "app.access": {
            "handlers": ["console"],
            "level": LOG_LEVEL,
            "propagate": False,
        },
    },
}
