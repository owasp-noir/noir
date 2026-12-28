from flask import Flask, request
import key_labels as labels
from key_labels import SORT, TAG as LABEL, session_key

app = Flask(__name__)
SORT = "-".join(("sort", "order"))
FIELD = "item"
BEFORE = FIELD
FIELD += "_count"
AFTER = FIELD + "_max"


@app.get("/alias")
def alias():
    return request.args[LABEL]


@app.get("/module")
def module():
    return request.cookies.get(labels.TAG)


@app.get("/sort")
def sort():
    return request.args.get(SORT)


@app.get("/before")
def before():
    return request.args[BEFORE]


@app.get("/after")
def after():
    return request.args[AFTER]


@app.get("/page")
def page():
    return request.args[labels.PAGE]


@app.get("/session")
def session():
    name = session_key()
    return request.cookies[name]


@app.get("/qualified")
def qualified():
    return request.cookies[labels.session_key()]


@app.get("/namespace")
def namespace():
    labels = type("Headers", (), {"TAG": "X-Tag", "ID": "X-Id"})
    return request.headers.get(labels.ID)


@app.post("/local")
def local():
    key = "order"
    key += "_id"
    return request.form[key]


@app.post("/tuple")
def pair():
    part = "file"
    return request.form[".".join((part, "name"))]


@app.get("/parts")
def parts():
    name = "".join(["X", "-", "Server"])
    return request.headers[name]


def read(data, key):
    return data.get(key)


@app.get("/forward")
def forward():
    return read(request.args, "_".join([BEFORE, "type"]))


@app.get("/bound")
def bound():
    return read(request.headers, "X-Order")


def by_method():
    if request.method == "GET":
        return request.args["filter"]
    return request.form["update"]


def shared():
    return by_method()


@app.route("/shared", methods=["GET", "POST"])
def view():
    return shared()


@app.get("/replaced")
def replaced():
    labels = type("First", (), {"ID": "initial"})
    labels.ID = "old"
    labels = type("Second", (), {"ID": "current"})
    return request.args[labels.ID]
