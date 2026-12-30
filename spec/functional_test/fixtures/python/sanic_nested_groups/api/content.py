from sanic import Blueprint
from sanic.response import text

authors = Blueprint("authors", url_prefix="/authors")
content = Blueprint.group(authors, url_prefix="/content")


@authors.route("/<name>", methods=["GET", "PUT"])
async def author(request, name):
    return text(name)
