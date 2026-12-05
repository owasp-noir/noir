from django.urls import path

from . import views

# The comprehension target shadows this module-level string.
name = "shadow"
SECTIONS = {"sa": views.sa, "sb": views.sb}
urlpatterns = [path(f"{name}/<int:pk>/", view) for name, view in SECTIONS.items()]
