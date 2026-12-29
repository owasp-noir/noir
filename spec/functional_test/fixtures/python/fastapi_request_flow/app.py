from types import SimpleNamespace

import fastapi as fa
from fastapi import FastAPI, Request
from starlette.requests import Request as Incoming

app = FastAPI()
TRACE = "X-Trace"


@app.get("/ordered")
async def ordered(req: Request):
    values = {"before": 1}
    values.get("before")
    values = req.query_params
    page = values.get("page")
    values = {}
    return page, values.get("after")


@app.get("/aliases")
async def aliases(req: Incoming):
    proxy = req
    data = proxy.headers
    copy = data
    return copy[TRACE], proxy.cookies.get("session")


@app.get("/copied")
async def copied(req: fa.Request):
    values = dict(req.query_params)
    values["written"] = True
    key = "pa" + "ge"
    return values["written"], values.get(key)


@app.post("/body")
async def body(req: Request):
    payload = await req.json()
    name = payload.get("name")
    payload = {}
    return name, payload.get("default")


@app.post("/upload")
async def upload(req: Request):
    async with req.form(max_files=1) as fields:
        return fields.getlist("file")


@app.get("/scopes")
async def scopes(req: Request):
    def local(req):
        return req.headers.get("shadowed")

    if False:
        req.cookies.get("dead")
    return req.query_params.getlist("tag")
    req.headers["unreachable"]


@app.get("/local")
async def local(req: Request):
    other = SimpleNamespace(req=SimpleNamespace(headers={}), cookies={})
    other.req.headers.get("unrelated")
    req = other
    return req.cookies.get("local")


@app.get("/merged/{item}")
async def merged(req: Request, item: str):
    values = {**req.query_params, **req.path_params}
    return values["item"], values.get("page")


@app.get("/reverse/{item}")
async def reverse(req: Request, item: str):
    values = {**req.path_params, **req.query_params}
    return values.get("item")
