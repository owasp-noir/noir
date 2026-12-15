import django.views.generic
import django.contrib.auth.views
from django.urls import path

urlpatterns = [
    path("logout/", django.contrib.auth.views.LogoutView.as_view()),
    path("redirect/", django.views.generic.RedirectView.as_view(url="/")),
]
