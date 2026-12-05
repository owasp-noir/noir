from django.urls import path

from .tables import IMPORTED

# The table lives in another module: left unresolved, never `/{name}/`.
urlpatterns = [path(f"{name}/", view) for name, view in IMPORTED.items()]
