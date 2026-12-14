from django.contrib.auth import views as auth_views
from django.contrib.auth.views import (
    LogoutView,
)
from django.views.generic import RedirectView

from .base import BaseAdd, BaseEditor, BaseJump, BasePage, BaseReset, DashboardBase, ExportBase


class NoteAdd(BaseAdd):
    pass


class ProfileEdit(BaseEditor):
    pass


class About(BasePage):
    pass


class Export(ExportBase):
    pass


class Dashboard(DashboardBase):
    pass


class SiteLogin(auth_views.LoginView):
    template_name = "login.html"


class SiteLogout(LogoutView):
    pass


class SitePasswordChange(auth_views.PasswordChangeView):
    pass


class SitePasswordReset(BaseReset):
    pass


# RedirectView redirects every verb, whatever the subclass is named.
class GoCreate(RedirectView):
    url = "/about/"


class Hop(BaseJump):
    pass
