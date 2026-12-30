# `audit` and `security` are other objects than those in app.py.
from sanic import Blueprint
from sanic.response import text

audit = Blueprint("tool_audit", url_prefix="/log")
security = Blueprint.group(audit, url_prefix="/inner")
tools = Blueprint.group(security, url_prefix="/tools")


@audit.get("/tail")
async def tail(request):
    return text("tail")
