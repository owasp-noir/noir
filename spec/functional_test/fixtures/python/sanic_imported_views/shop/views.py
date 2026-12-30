from sanic.response import text
from sanic.views import HTTPMethodView

from .base import ReadBase

DEBUG = False


class OrderView(HTTPMethodView):
    async def get(self, request):
        return text("orders")

    async def post(self, request):
        return text(request.json["sku"])

    def query(self, table):
        return table


class ChildView(ReadBase):
    put = None

    async def patch(self, request):
        return text(request.form.get("title"))


class ClosedView(HTTPMethodView):
    async def get(self, request):
        return text("closed")

    async def delete(self, request):
        return text("deleted")

    get = None


class SwitchView(ReadBase):
    if DEBUG:
        async def delete(self, request):
            return text("deleted")
    else:
        async def put(self, request):
            return text("put")


class TrimmedView(HTTPMethodView):
    async def get(self, request):
        return text("trimmed")

    async def post(self, request):
        return text("gone")


TrimmedView.post = None


def read_only(view):
    view.post = None
    return view


@read_only
class MarkedView(OrderView):
    async def post(self, request):
        return text("gone")


order_view = OrderView.as_view()


async def health(request):
    return text(request.headers.get("X-Probe"))
