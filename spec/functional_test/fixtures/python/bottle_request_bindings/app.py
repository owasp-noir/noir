from bottle import Bottle, request

app = Bottle()


@app.get("/aliases")
def aliases():
    query = request.query
    copied = query
    query = {}
    return copied.get("search"), query.get("local")


@app.get("/order")
def order():
    query = {}
    query.get("before")
    query = request.query
    query = query.get("term")
    return query.get("after")


@app.get("/writes")
def writes():
    request.query["written"] = "server"
    del request.query["deleted"]
    return request.query["read"]


@app.get("/attributes")
def attributes():
    values = request.query
    backup = values
    values = {}
    request.query.generated = "local"
    request.query.removed = "local"
    del request.query.removed
    keys = request.query.keys
    return {"search": backup.search, "page": request.query.page, "count": len(keys())}


@app.post("/copies")
def copies():
    form = request.forms.copy()
    return form.get("email"), request.query.copy().get("lang")


@app.get("/rebound")
def rebound():
    from types import SimpleNamespace

    import bottle

    req = bottle.request
    value = req.query.term
    req = SimpleNamespace(query=SimpleNamespace(ignored="local"))
    return value, req.query.ignored
