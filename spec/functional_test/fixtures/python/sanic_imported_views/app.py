from sanic import Sanic
from views import ItemView

import shop.early
import shop.history
from shop.admin import api, cart_bp as admin_bp, late_bp, switch_bp, v2_bp
from shop.cart import cart_bp
from shop.edges import preset_bp, register_edges
from shop.register import DEBUG, north_bp, register, south_bp

app = Sanic("a")
app.add_route(ItemView.as_view(), "/items/<item_id:int>")
app.blueprint(cart_bp)
app.blueprint(admin_bp, url_prefix="/admin")
app.blueprint(api)
app.blueprint(late_bp, url_prefix="/unresolved/late")
app.blueprint(v2_bp, url_prefix="/current")
app.blueprint(north_bp)
app.blueprint(south_bp)
if DEBUG:
    app.blueprint(switch_bp, url_prefix="/unresolved/debug")
    app.add_route(ItemView.as_view(), "/unresolved/debug-item")
else:
    app.blueprint(switch_bp)
register(app)
app.blueprint(preset_bp)
register_edges(app)
