from flask import Blueprint

users_v1 = Blueprint("users_v1", __name__)
orders = Blueprint("orders", __name__)


@users_v1.get("/users/<int:uid>")
def v1_user(uid):
    return "v1"


@orders.get("/orders/")
def v1_orders():
    return "orders"
