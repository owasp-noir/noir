from django.urls import path

from . import views

# The table gains an entry after its literal: left unread.
TABLE = {"x": views.alpha}
TABLE["y"] = views.beta
urlpatterns = [path(f"{key}/", view) for key, view in TABLE.items()]
