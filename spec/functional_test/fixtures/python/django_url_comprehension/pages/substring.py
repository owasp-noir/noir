from django.urls import path

from . import views

# `("ab")` is a string, so this is a substring test: left unread.
LETTERS = {"a": views.alpha, "ab": views.beta}
urlpatterns = [path(f"{k}/", v) for k, v in LETTERS.items() if k not in ("ab")]
