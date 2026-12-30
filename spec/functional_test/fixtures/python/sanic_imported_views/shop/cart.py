from sanic import Blueprint

from . import left
from .right import View

cart_bp = Blueprint("cart", url_prefix="/cart")
cart_bp.add_route(View.as_view(), "/checkout")
cart_bp.add_route(left.View.as_view(), "/summary")
