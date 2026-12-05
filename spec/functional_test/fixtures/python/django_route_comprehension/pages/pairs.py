from django.urls import path

from . import views

ROUTES = [
    ("alpha", views.alpha),
    ("beta", views.beta),
]
urlpatterns = [
    path(f"{slug}/", view)
    for slug, view in ROUTES
]
