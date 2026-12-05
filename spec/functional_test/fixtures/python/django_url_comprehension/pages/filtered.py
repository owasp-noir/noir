from django.urls import path

from . import views

# Only the keys outside the tuple: /filtered/alpha/, /filtered/gamma/.
KINDS = {"alpha": views.alpha, "beta": views.beta, "gamma": views.gamma}
urlpatterns = [
    path(f"{kind}/", view)
    for kind, view in KINDS.items()
    if kind not in ("beta", "delta")
]
