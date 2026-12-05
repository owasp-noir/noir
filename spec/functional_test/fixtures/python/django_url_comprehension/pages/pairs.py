from django.urls import path

from . import views

# A list of pairs, and a tuple of strings: /pairs/about/, /pairs/team/,
# /pairs/intro/, /pairs/faq/.
PAGES = [("about/", views.about), ("team/", views.team)]
urlpatterns = [path(route, view, name=route) for route, view in PAGES]
urlpatterns += [path(f"{slug}/", views.page) for slug in ("intro", "faq")]
