from sanic import Blueprint
from shop.views import OrderView

early_bp = Blueprint("early", url_prefix="/early")

import shop.mounter

early_bp.add_route(OrderView.as_view(), "/unresolved/early")
