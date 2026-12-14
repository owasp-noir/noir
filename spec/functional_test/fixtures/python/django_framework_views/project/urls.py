from django.urls import include, path
from django.views.generic import RedirectView

from accounts import views

urlpatterns = [
    # Views on a project base class that inherits a Django generic view.
    path("notes/new/", views.NoteAdd.as_view()),
    path("profile/", views.ProfileEdit.as_view()),
    path("about/", views.About.as_view()),
    # Project mixins named like edit views do not make a view take POST.
    path("export/", views.Export.as_view()),
    path("dashboard/", views.Dashboard.as_view()),
    # Subclasses of Django's auth views, directly and through a project base.
    path("login/", views.SiteLogin.as_view()),
    path("logout/", views.SiteLogout.as_view()),
    path("password/change/", views.SitePasswordChange.as_view()),
    path("password/reset/", views.SitePasswordReset.as_view()),
    # RedirectView mounted directly, subclassed, and through a project base.
    path("jump/", RedirectView.as_view(url="/about/")),
    path("go/", views.GoCreate.as_view()),
    path("hop/", views.Hop.as_view()),
    # Package URLconfs: the routes they declare, not a route at the prefix.
    path("auth/", include("django.contrib.auth.urls")),
    path("accounts/", include("allauth.urls")),
]
