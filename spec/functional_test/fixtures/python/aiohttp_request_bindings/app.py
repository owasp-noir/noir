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


app = web.Application()
app.add_routes(routes)
