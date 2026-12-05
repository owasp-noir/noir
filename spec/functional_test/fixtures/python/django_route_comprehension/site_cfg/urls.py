from django.urls import include, path

from . import views

SECTIONS = {"docs": views.docs, "blog": views.blog}

urlpatterns = [
    path("", views.home),
]
# Each entry of the literal table is one route: /docs/ and /blog/.
urlpatterns = [path(f"{name}/", view) for name, view in SECTIONS.items()] + urlpatterns
urlpatterns += [
    path("pairs/", include("pages.pairs")),
    path("names/", include("pages.names")),
    path("shadow/", include("pages.shadow")),
    path("filtered/", include("pages.filtered")),
    path("imported/", include("pages.imported")),
    path("local/", include("pages.local")),
    path("mutated/", include("pages.mutated")),
    path("loop/", include("pages.loop")),
    path("twice/", include("pages.twice")),
    path("nested/", include("pages.nested")),
    path("scoped/", include("pages.scoped")),
    path("forms/", include("pages.forms")),
]
