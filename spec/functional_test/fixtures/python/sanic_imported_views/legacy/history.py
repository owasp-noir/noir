# A sanic module that nothing imports; shop/history.py has the same name.
from shop.cart import cart_bp
from shop.views import OrderView

cart_bp.add_route(OrderView.as_view(), "/unresolved/legacy")
