# Runs before early.py adds its route, so the route misses this prefix.
from sanic import Sanic
from shop.early import early_bp

other = Sanic("other")
other.blueprint(early_bp, url_prefix="/mounted")
