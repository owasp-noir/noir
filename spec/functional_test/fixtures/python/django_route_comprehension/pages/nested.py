from django.urls import include, path

from . import views

N = {"na": views.na, "nb": views.nb}
urlpatterns = [
    path("nest/", include([path(f"{n}/", v) for n, v in N.items()])),
    path("rng/", include([path(f"page{i}/", views.paged) for i in range(2)])),
]
