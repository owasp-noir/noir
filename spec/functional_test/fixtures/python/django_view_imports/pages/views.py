import django.views.generic as g
from django.contrib.auth.views import LoginView as DjangoLogin
from django.views.generic import FormView, TemplateView


class BasePage(TemplateView):
    template_name = "page.html"


class SiteLogin(DjangoLogin):
    template_name = "login.html"


class Add(g.CreateView):
    fields = ["title"]


# Django serves a handler from anywhere in the MRO: both take the form's POST.
class Contact(BasePage, FormView):
    pass


class Contact2(FormView, BasePage):
    pass
