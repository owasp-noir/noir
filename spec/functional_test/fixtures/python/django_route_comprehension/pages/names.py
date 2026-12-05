from django.urls import path

from . import views

A = ["pa", "pb"]
B = ["qa", "qb"]
C = ["ra", "rb"]
urlpatterns = [path(n + "/", views.names) for n in A]
# `%` and `.format` are not evaluated: no route rather than `/%s/` or `/{}/`.
urlpatterns += [path("%s/" % n, views.pct) for n in B]
urlpatterns += [path("{}/".format(n), views.fmt) for n in C]
# Plain literals joined with `+` are one route, `/literal/`.
urlpatterns += [path("lit" + "eral/", views.literal)]
