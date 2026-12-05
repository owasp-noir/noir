from django.conf import settings
from django.urls import path

from . import views

L = ["la", "lb"]
# A sliced or conditional comprehension is not expanded: the slice serves
# only `sq/la/`, so neither entry is reported rather than both.
urlpatterns = [path(f"sq/{k}/", views.alpha) for k in L][:1]
urlpatterns += [path(f"cond/{k}/", views.alpha) for k in L] if settings.DEBUG else []
# A generator consumed whole by list() is one route per entry.
urlpatterns += list(path(f"gen/{k}/", views.beta) for k in L)
# A statement loop is not evaluated: no `/st/{k}/`.
for k in L:
    urlpatterns += [path(f"st/{k}/", views.beta)]
urlpatterns += [path("kept/", views.alpha)]
