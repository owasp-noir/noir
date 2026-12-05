from django.urls import path

from . import views

# A statement loop appending to urlpatterns is not read.
TABLE = {"la": views.alpha, "lb": views.beta}
urlpatterns = []
for name, view in TABLE.items():
    urlpatterns.append(path(f"{name}/", view))
