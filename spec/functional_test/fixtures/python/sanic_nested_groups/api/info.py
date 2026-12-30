from sanic import Blueprint
from sanic.response import text

info = Blueprint("info", url_prefix="/info")


@info.get("/about")
async def about(request):
    return text("about")
