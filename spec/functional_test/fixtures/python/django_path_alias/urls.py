from django.urls import path as route
from views import health
urlpatterns = [route('health/', health)]
