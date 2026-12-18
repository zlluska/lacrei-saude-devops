"""URL configuration for the Lacrei Saude DevOps challenge API."""

from django.urls import path

from health.views import health_check, liveness_check, readiness_check, root_status

urlpatterns = [
    path("", root_status, name="root-status"),
    path("health", health_check, name="health-check"),
    path("health/", health_check, name="health-check-slash"),
    path("health/live", liveness_check, name="health-live"),
    path("health/live/", liveness_check, name="health-live-slash"),
    path("health/ready", readiness_check, name="health-ready"),
    path("health/ready/", readiness_check, name="health-ready-slash"),
]
