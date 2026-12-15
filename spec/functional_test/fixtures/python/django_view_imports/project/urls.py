import django.views.generic as generic
from django.contrib.auth.views import (
    LogoutView,
)
from django.urls import include, path
from django.views.generic import RedirectView as Redirect

from pages import views

# The tuple form of a package include, with a namespace, in a local list.
auth_patterns = [
    path("auth/", include(("django.contrib.auth.urls", "auth"), namespace="staff-auth")),
]

urlpatterns = [
    # Django's views mounted directly: a multi-line import, an alias and a
    # module alias.
    path("logout/", LogoutView.as_view()),
    path("redirect/", Redirect.as_view(url="/")),
    path("generic-redirect/", generic.RedirectView.as_view(url="/")),
    # Views that inherit Django's through an alias or a module alias, and
    # through more than one Django base.
    path("login/", views.SiteLogin.as_view()),
    path("add/", views.Add.as_view()),
    path("contact/", views.Contact.as_view()),
    path("contact2/", views.Contact2.as_view()),
    path("staff/", include(auth_patterns)),
    path("go/", views.Go.as_view()),
    path("account/", views.Account.as_view()),
    # Two plain imports of Django modules, in either order.
    path("auth-first/", include("project.urls_auth_first")),
    path("generic-first/", include("project.urls_generic_first")),
    # Django concatenates an include's pattern with its children's.
    path("auth-", include("django.contrib.auth.urls")),
    # Another package's views named like Django's.
    path("sso/", include("sso.urls")),
]
