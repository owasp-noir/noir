from django.urls import include, path

from . import views

SECTIONS = {"docs": views.docs, "blog": views.blog}
urlpatterns = [path(f"{name}/", view) for name, view in SECTIONS.items()]
urlpatterns += [
    path("pairs/", include("pages.pairs")),
    path("filtered/", include("pages.filtered")),
    path("substring/", include("pages.substring")),
    path("leaked/", include("pages.leaked")),
    path("mutated/", include("pages.mutated")),
]
