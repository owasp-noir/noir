import json

from aiohttp import web

routes = web.RouteTableDef()


@routes.post("/payload")
async def payload(request):
    data = await request.json(loads=json.loads)
    copied = data
    data = {}
    return web.json_response({"name": copied["name"], "local": data.get("local")})


@routes.get("/query")
async def query(request):
    params = request.query
    copied = params
    params = {}
    return web.Response(text=copied.get("q") or params.get("local"))


@routes.get("/url-alias")
async def url_alias(request):
    req = request
    url = req.rel_url
    params = url.query
    return web.Response(text=params["page"] or req.rel_url.query.get("limit"))


@routes.get("/url-rebound")
async def url_rebound(request):
    url = request.rel_url
    first = url.query["original"]
    url = url.with_query({"local": "internal"})
    return web.Response(text=first or url.query["local"])


@routes.get("/url-fields")
async def url_fields(request):
    params = request.rel_url.query.copy()
    return web.Response(text=params.get("lang") or request.rel_url.query.get("sort"))


app = web.Application()
app.add_routes(routes)
