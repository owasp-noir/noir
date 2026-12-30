# Views and the sanic blueprint they are added to both come from other modules.
from .admin import late_bp, vendor_bp
from .cart import cart_bp
from .left import View
from .views import health


class Notes(View):
    async def post(self, request):
        return None


async def plain(request):
    return None


cart_bp.add_route(View.as_view(), "/history")
cart_bp.add_route(Notes.as_view(), "/notes")
cart_bp.add_route(plain, "/plain")
cart_bp.add_route(health, "/health")
vendor_bp.add_route(View.as_view(), "/unresolved/prefix")
late_bp.add_route(View.as_view(), "/a")
