"""URL configuration for the Lacrei Saude DevOps challenge API."""

from django.urls import path

from health.views import health_check

urlpatterns = [
    path("health", health_check, name="health-check"),
    path("health/", health_check, name="health-check-slash"),
]
