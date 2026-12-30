from sanic.response import text
from sanic.views import HTTPMethodView

from store import load_item


class ItemView(HTTPMethodView):
    async def get(self, request, item_id):
        return text(load_item(item_id, request.args.get("fields")))
