from sanic.views import HTTPMethodView


class View(HTTPMethodView):
    async def post(self, request):
        return None
