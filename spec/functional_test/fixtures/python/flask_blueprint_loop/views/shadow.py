# A table entry with the same name as the loop variable is the module
# Blueprint `bp` as it was when the table was built, not the loop target.
from flask import Flask, Blueprint

shadow_app = Flask(__name__)

bp = Blueprint("bp", __name__)
shadow_other = Blueprint("shadow_other", __name__)


@bp.route("/shadow")
def shadow():
    return ""


@shadow_other.route("/other")
def other():
    return ""


SHADOW = {"/sb": bp, "/sa": shadow_other}
for prefix, bp in SHADOW.items():
    shadow_app.register_blueprint(bp, url_prefix=prefix)
