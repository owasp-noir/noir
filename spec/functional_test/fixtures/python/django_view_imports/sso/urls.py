from django.urls import path
from django_cas_ng.views import LoginView, LogoutView

# django-cas-ng's views, not Django's: its LogoutView serves GET only.
urlpatterns = [
    path("login/", LoginView.as_view()),
    path("logout/", LogoutView.as_view()),
]
