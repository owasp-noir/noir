from django.urls import path

from . import views

# The loop leaves `name` bound to "b", not the module string "foo".
name = "foo"
for name in ["a", "b"]:
    pass
urlpatterns = [path(f"{name}/", views.alpha)]
