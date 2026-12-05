from django.urls import path, re_path

from . import views

X = {"ra": views.ra, "rb": views.rb}
Y = {"ga": views.ga, "gb": views.gb}
# Two comprehensions binding the same target name to different tables.
urlpatterns = [re_path(rf"^{name}/$", view) for name, view in X.items()]
urlpatterns += [path(f"{name}/", view) for name, view in Y.items()]
urlpatterns += [path("plain/", views.ordinary)]
