from sanic import Blueprint, Sanic
from sanic.response import text

from api import api
from api.pets import pets as pet_group
from other import tools

audit = Blueprint("audit", url_prefix="/audit")
roles = Blueprint("roles", url_prefix="/roles")
billing = Blueprint("billing", url_prefix="/billing")
flat = Blueprint("flat", url_prefix="/flat")


@audit.get("/events")
async def audit_events(request):
    return text("events")


@roles.get("/<role_id:int>")
async def get_role(request, role_id):
    return text(str(role_id))


@billing.post("/charge")
async def charge(request):
    return text("charge")


@flat.get("/list")
async def flat_list(request):
    return text("flat")


async def role_log(request):
    return text("log")


roles.add_route(role_log, "/log")
security = Blueprint.group(audit, roles, url_prefix="/security")
admin = Blueprint.group(security, billing, url_prefix="/admin")


def unused(app):
    dev = Blueprint.group(admin, url_prefix="/dev")
    return dev


app = Sanic("nested")
app.blueprint(api)
app.blueprint(admin)
app.blueprint(Blueprint.group(flat, url_prefix="/one"))
app.blueprint(pet_group, url_prefix="/shop")
app.blueprint(tools)
