from sanic import Blueprint
from sanic.response import text

cats = Blueprint("cats", url_prefix="/cats")
pets = Blueprint.group(cats, url_prefix="/pets")


@cats.get("/")
async def list_cats(request):
    return text("cats")
