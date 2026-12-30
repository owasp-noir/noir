from sanic import Blueprint
from vendor_views import VENDOR_PREFIX

from .left import View as LeftView
from .right import View

# The variable name of the blueprint in cart.py.
cart_bp = Blueprint("admin", url_prefix="/replaced")
cart_bp.add_route(View.as_view(), "/audit")

reports_bp = Blueprint("reports", url_prefix="/reports")
reports_bp.add_route(LeftView.as_view(), "/daily")
vendor_bp = Blueprint("vendor", url_prefix=VENDOR_PREFIX)
api = Blueprint.group(reports_bp, vendor_bp, url_prefix="/api", version=2)

# Never mounted.
retired_bp = Blueprint("retired", url_prefix="/unresolved/retired")
retired_bp.add_route(View.as_view(), "/a")
# Mounted in both arms of an if/else.
switch_bp = Blueprint("switch", url_prefix="/unresolved/switch")
switch_bp.add_route(View.as_view(), "/a")
# history.py adds a route, maybe after the mount.
late_bp = Blueprint("late", url_prefix="/unresolved/own")


class Status(LeftView):
    async def post(self, request):
        return None


v2_bp = Blueprint("v2", url_prefix="/replaced", version=2)
v2_bp.add_route(Status.as_view(), "/status")
