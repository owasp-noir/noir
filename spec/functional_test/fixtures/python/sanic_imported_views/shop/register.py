# Sanic registrations whose handler is declared in another module.
from sanic import Blueprint
from sanic.views import HTTPMethodView
from vendor_views import VendorView, login_required

import shop.left
import shop.right
from shop import views as shop_views
from shop.stock import StockView
from shop.views import ChildView, ClosedView, OrderView as Orders, SwitchView, order_view
from shop.views import health as health_check

try:
    from shop.left import View as Fallback
except ImportError:
    from shop.right import View as Fallback


class LocalBase(HTTPMethodView):
    async def get(self, request):
        return None


class LocalView(LocalBase):
    async def post(self, request):
        return None


DEBUG = False
north_bp = Blueprint("north", url_prefix="/north")
south_bp = Blueprint("south", url_prefix="/south")


def register_region(router):
    router.add_route(LocalView.as_view(), "/region")


register_region(north_bp)
register_region(south_bp)


def register_left(app):
    from shop.left import View

    app.add_route(View.as_view(), "/left")


def register_right(app):
    from shop.right import View

    app.add_route(View.as_view(), "/right")


def register_given(app, Orders):
    app.add_route(Orders.as_view(), "/unresolved/parameter")


def register(app):
    app.add_route(LocalView.as_view(), "/local")
    app.add_route(Orders.as_view(), "/orders/alias")
    app.add_route(shop_views.OrderView.as_view(), "/orders/module")
    app.add_route(shop.right.View.as_view(), "/orders/dotted")
    app.add_route(handler=Orders.as_view(), uri="/orders/narrowed", methods=["GET"])
    app.add_route(order_view, "/orders/exported")
    bound = ChildView.as_view()
    app.add_route(bound, "/bound")
    app.add_route(ChildView.as_view(), "/child")
    app.add_route(ClosedView.as_view(), "/closed")
    app.add_route(SwitchView.as_view(), "/switched")
    app.add_route(StockView.as_view(), "/stock")
    app.add_route(health_check, "/health")
    app.add_route(VendorView.as_view(), "/unresolved/vendor")
    app.add_route(Fallback.as_view(), "/unresolved/fallback")
    app.add_route(login_required(Orders.as_view()), "/unresolved/wrapped")
    register_left(app)
    register_right(app)
