from flask import Flask, request
from models import Options as Inputs, Empty, Custom, Unrelated

app = Flask(__name__)


class Choices(dict):
    pass


def other():
    return request.headers.get("X-Unrelated")


@app.get("/views/native")
def read_native():
    return dict(request.args.items()).get("page")


@app.get("/views/imported")
def read_imported():
    return Inputs(request.args.items())["mode"]


@app.get("/views/local")
def read_local():
    return Choices(request.headers.items()).get("X-Trace")


@app.get("/views/alias")
def read_alias():
    pairs = request.args.items()
    values = Inputs(pairs)
    return "count" in values, values.get("sort")


@app.get("/views/mapping")
def read_mapping():
    return Inputs(request.cookies).get("session")


@app.get("/views/overrides")
def read_overrides():
    values = Inputs(request.args.items(), hidden=1)
    return values["hidden"], values["term"]


@app.get("/views/initializer")
def read_initializer():
    return Empty(request.args.items()).get("ghost")


@app.get("/views/allocator")
def read_allocator():
    return Custom(request.args.items()).get("ghost")


@app.get("/views/unrelated")
def read_unrelated():
    return Unrelated(request.args.items()).get("ghost")


@app.get("/views/rebound")
def read_rebound():
    Inputs = lambda data: {}
    return Inputs(request.args.items()).get("ghost")


@app.get("/views/pairs")
def read_pairs():
    pairs = request.args.items()
    return "ghost" in pairs


@app.route("/views/guarded", methods=["GET", "POST"])
def read_guarded():
    if request.method == "POST":
        return dict(request.form.items())["total"]
    return request.args["term"]


@app.route("/views/direct", methods=["GET", "POST"])
def read_direct():
    values = request.args
    return values["before"], request.form.get("after")


@app.get("/views/constant")
def read_constant():
    return "ok"
