from django.urls import path

from . import views

# A module-level string read by an f-string route; the same name is a loop
# target only inside an unrelated helper.
prefix = "api"
urlpatterns = [path(f"{prefix}/home/", views.alpha)]


def legacy():
    for prefix in ["old"]:
        print(prefix)
