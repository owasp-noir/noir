from django.contrib.auth.views import PasswordResetView
from django.views.generic import CreateView, FormView, ListView, RedirectView, TemplateView


class BaseAdd(CreateView):
    fields = ["title"]


class BaseEditor(FormView):
    template_name = "editor.html"


class BasePage(TemplateView):
    template_name = "page.html"


class BaseReset(PasswordResetView):
    template_name = "reset.html"


class BaseJump(RedirectView):
    url = "/about/"


# Project mixins whose names only look like Django's edit views.
class CreateTimestampMixin:
    pass


class FormattingMixin:
    pass


class ExportBase(CreateTimestampMixin, ListView):
    template_name = "export.html"


class DashboardBase(FormattingMixin, TemplateView):
    template_name = "dashboard.html"
