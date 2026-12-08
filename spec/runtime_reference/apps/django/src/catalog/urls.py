from django.urls import path
from rest_framework.decorators import action
from rest_framework.response import Response
from rest_framework.routers import SimpleRouter
from rest_framework.views import APIView
from rest_framework.viewsets import ViewSet


class Inventory(APIView):
    def get(self, request, edition):
        return Response({"edition": edition})

    def patch(self, request, edition):
        return Response({"edition": edition})


class Books(ViewSet):
    def list(self, request):
        return Response([])

    def retrieve(self, request, pk):
        return Response({"id": pk})

    @action(detail=True, methods=["post"], url_path="reserve")
    def reserve(self, request, pk):
        return Response({"id": pk})


router = SimpleRouter(use_regex_path=False)
router.register("books", Books, basename="book")
urlpatterns = [path("editions/<int:edition>/", Inventory.as_view()), *router.urls]
