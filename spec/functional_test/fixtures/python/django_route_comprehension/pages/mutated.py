from django.urls import path

from . import views

# The table changes after its literal binding: left unresolved.
PAGES = {"ma": views.ma}
PAGES["mz"] = views.mz
urlpatterns = [path(f"{key}/", view) for key, view in PAGES.items()]
