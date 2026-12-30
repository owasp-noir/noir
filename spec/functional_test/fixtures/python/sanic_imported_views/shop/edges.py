from sanic import Blueprint
from shop.views import MarkedView, OrderView, TrimmedView

preset_bp = Blueprint("preset", url_prefix="/preset")
preset_bp.add_route(OrderView.as_view(), "/unresolved/setattr")
setattr(preset_bp, "url_prefix", "/moved")


def register_edges(app):
    app.add_route(OrderView.as_view(), "/positional", ["GET"], None, None, 2)
    app.add_route(TrimmedView.as_view(), "/trimmed")
    app.add_route(MarkedView.as_view(), "/unresolved/decorated")
