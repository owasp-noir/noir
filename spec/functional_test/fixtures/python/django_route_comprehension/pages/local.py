from django.urls import path

from . import views


def make():
    table = {"fa": views.fa, "fb": views.fb}
    return [path(f"{k}/", v) for k, v in table.items()]


urlpatterns = make()
