# The table is mutated from another module (plugins.py) before the loop
# runs, so it is not certain: left as before.
from flask import Flask, Blueprint

f4c_users_v1 = Blueprint("f4c_users_v1", __name__)
f4c_orders = Blueprint("f4c_orders", __name__)
f4c_users_v2 = Blueprint("f4c_users_v2", __name__)


@f4c_users_v1.route("/f4c-users/<int:uid>")
def f4c_user(uid):
    return ""


@f4c_orders.route("/f4c-orders/")
def f4c_orders_list():
    return ""


@f4c_users_v2.route("/v2only")
def f4c_v2only():
    return ""


F4C_MOUNTS = {"/x": f4c_users_v1, "/y": f4c_orders}


def create():
    app = Flask(__name__)
    import plugins  # noqa: F401

    for prefix, bp in F4C_MOUNTS.items():
        app.register_blueprint(bp, url_prefix=prefix)
    return app
