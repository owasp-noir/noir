from sanic.views import HTTPMethodView


class LevelView(HTTPMethodView):
    async def delete(self, request):
        return None
