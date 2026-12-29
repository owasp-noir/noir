from types import SimpleNamespace

from flask import Flask, request
import chain_sources as fields
from chain_sources import inner as replaced, middle

app = Flask(__name__)

if False:
    fields = None
    fields.select = None


def outer():
    return middle()


@app.route("/guard", methods=["GET", "POST"])
def guard():
    return outer()


@app.get("/siblings")
def siblings():
    return fields.select(request.args, "first"), fields.select(request.headers, "Second")


@app.get("/factory")
def factory():
    data = fields.headers()
    return data.get("Third")


@app.get("/shadow")
def shadow():
    fields = SimpleNamespace(inner=lambda: None)
    return fields.inner()


@app.get("/parameter")
def parameter(fields=SimpleNamespace(inner=lambda: None)):
    return fields.inner()


@app.get("/unreachable")
def unreachable():
    if False:
        return fields.inner()
    return "ok"


@app.get("/nested")
def nested():
    def unused():
        return fields.inner()

    return "ok"


@app.get("/discarded")
def discarded():
    return fields.discarded()


replaced = lambda: None


@app.get("/import")
def imported():
    return replaced()


def local():
    return request.cookies.get("obsolete")


local = lambda: None


@app.get("/local")
def rebound():
    return local()


class Other:
    def same_name(self):
        return request.args.get("wrong")


def same_name():
    return request.cookies.get("session")


@app.get("/same")
def same():
    return same_name()


def loop(value):
    if value:
        return loop(False)
    return request.args.get("cursor")


@app.get("/recursive")
def recursive():
    return loop(True)


@app.get("/overwritten")
def overwritten():
    data = dict(request.args)
    data["fixed"] = "local"
    return fields.select(data, "fixed"), fields.select(data, "remote")
