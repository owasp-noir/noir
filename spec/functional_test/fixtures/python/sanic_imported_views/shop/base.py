from sanic.response import text
from sanic.views import HTTPMethodView


class ReadBase(HTTPMethodView):
    async def get(self, request):
        return text(request.args.get("page"))

    async def put(self, request):
        return text("put")
