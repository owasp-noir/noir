from django.urls import path

from . import views

T = {"ka": views.ka, "kb": views.kb, "kc": views.kc}
urlpatterns = [path(f"{k}/", v) for k, v in T.items() if k != "kb"]
urlpatterns += [path(f"only/{k}/", v) for k, v in T.items() if k in ("ka",)]
