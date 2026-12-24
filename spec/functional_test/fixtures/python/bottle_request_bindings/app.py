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
