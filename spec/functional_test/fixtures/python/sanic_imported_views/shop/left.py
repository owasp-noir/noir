from sanic.views import HTTPMethodView


class View(HTTPMethodView):
    async def get(self, request):
        return None
