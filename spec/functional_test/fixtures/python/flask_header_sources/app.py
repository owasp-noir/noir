from types import SimpleNamespace

from flask import Flask, request
from readers import agent, copy_with_defaults, headers as incoming, identity, local_only, queries, read

app = Flask(__name__)
defaults = SimpleNamespace(headers={"internal": "fixed"})


@app.get("/account")
def account():
    return identity()


@app.get("/client")
def client():
    return agent(request)


@app.get("/download")
def download():
    data = incoming()
    return read(data)


@app.get("/media")
def media():
    data = incoming()
    return data["Accept"]


@app.get("/query")
def query():
    args = queries()
    return args.get("page")


@app.get("/overrides")
def overrides():
    data = copy_with_defaults()
    return data["X-Local"], data.get("X-Remote")


@app.get("/snapshots")
def snapshots():
    first = queries()
    second = queries()
    first["limit"] = "internal"
    return first["limit"], second["limit"]


@app.get("/alias")
def alias():
    req = request
    return req.accept_languages, req.if_none_match


@app.get("/metadata")
def metadata():
    return request.mimetype, request.content_type, request.mimetype_params


@app.get("/filtered")
def filtered():
    data = local_only()
    return data["internal"]


@app.get("/shadow")
def shadow(request=defaults):
    return request.headers["internal"]


@app.get("/reassigned")
def reassigned():
    data = queries()
    data = {"local": "fixed"}
    return data.get("local")


@app.get("/other")
def other():
    request = SimpleNamespace(origin="internal")
    return request.origin


@app.get("/ignored")
def ignored():
    if False:
        return request.if_match
    return "ok"


@app.route("/conditional", methods=["GET", "POST"])
def conditional():
    if request.method == "GET":
        return request.range
    return request.origin


@app.get("/explicit")
def explicit():
    return request.headers["user-agent"], request.user_agent


@app.get("/implicit")
def implicit():
    return request.user_agent, request.headers["user-agent"]


@app.get("/separate")
def separate():
    return request.origin, request.args["Origin"], request.args["origin"]


@app.get("/unused")
def unused():
    def nested():
        return request.authorization

    return "ok"
