"""App configuration for health."""

from django.apps import AppConfig


class HealthConfig(AppConfig):
    """Configuration for the health check app."""

    default_auto_field = "django.db.models.BigAutoField"
    name = "health"
