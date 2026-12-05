# register_blueprint() inside a `for` loop over a literal table registers
# every entry with its own url_prefix (issue #4122).
from flask import Flask, Blueprint

from views.v1 import users_v1, orders
from views.v2 import users_v2

app = Flask(__name__)

list_a = Blueprint("list_a", __name__)
list_b = Blueprint("list_b", __name__)
inline_a = Blueprint("inline_a", __name__)
inline_b = Blueprint("inline_b", __name__)
own_a = Blueprint("own_a", __name__, url_prefix="/own-a")
mut_a = Blueprint("mut_a", __name__)
reassigned = Blueprint("reassigned", __name__)
notbp_ok = Blueprint("notbp_ok", __name__)
plain = Blueprint("plain", __name__)


@list_a.route("/a")
def la():
    return ""


@list_b.route("/b")
def lb():
    return ""


@inline_a.route("/ia")
def ia():
    return ""


@inline_b.route("/ib")
def ib():
    return ""


@own_a.route("/oa")
def oa():
    return ""


@mut_a.route("/m")
def m():
    return ""


@reassigned.route("/r")
def r():
    return ""


@notbp_ok.route("/n")
def n():
    return ""


@plain.route("/p")
def p():
    return ""


def make_thing():
    return None


# The issue: a dict table walked with .items().
MOUNTS = {
    "/api/v1": users_v1,
    "/api/v1/shop": orders,
    "/api/v2": users_v2,
}
for prefix, bp in MOUNTS.items():
    app.register_blueprint(bp, url_prefix=prefix)

# A second loop in the same file: a list of (prefix, blueprint) tuples.
LIST_MOUNTS = [
    ("/lt", list_a),
    ("/lt", list_b),
]
for pfx, blue in LIST_MOUNTS:
    app.register_blueprint(blue, url_prefix=pfx)

# An inline literal table, blueprint first.
for ib_bp, ib_prefix in [(inline_a, "/inline-a"), (inline_b, "/inline-b")]:
    app.register_blueprint(ib_bp, url_prefix=ib_prefix)

# No url_prefix: the blueprint keeps its own.
for _name, own in {"own": own_a}.items():
    app.register_blueprint(own)

# The table is mutated after it is built: left as before.
MUTATED = {"/mut": mut_a}
MUTATED["/mut2"] = mut_a
for mp, mb in MUTATED.items():
    app.register_blueprint(mb, url_prefix=mp)

# The loop body rewrites the prefix: left as before.
REWRITTEN = {"/re": reassigned}
for rp, rb in REWRITTEN.items():
    rp = "/x" + rp
    app.register_blueprint(rb, url_prefix=rp)

# An entry that is not a Blueprint: left as before.
NOT_ALL_BLUEPRINTS = {"/nb": notbp_ok, "/nf": make_thing}
for np_, nb in NOT_ALL_BLUEPRINTS.items():
    app.register_blueprint(nb, url_prefix=np_)

app.register_blueprint(plain, url_prefix="/plain")
