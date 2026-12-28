from flask import Flask, request

app = Flask(__name__)


@app.route("/membership", methods=["GET", "POST", "PUT"])
def membership():
    if request.method in ("POST", "PUT"):
        return request.headers["Write"]
    return request.args["page"]


@app.route("/excluded", methods=["GET", "POST", "DELETE"])
def excluded():
    if request.method not in {"POST", "DELETE"}:
        return request.cookies["locale"]
    return request.args["change"]


@app.route("/reversed", methods=["GET", "POST"])
def reversed_test():
    if "GET" != request.method:
        return request.form["title"]
    else:
        return request.headers["Read"]


@app.route("/inline", methods=["GET", "POST", "PATCH"])
def inline():
    if request.method == "GET": return request.args["item"]
    elif request.method == "POST": return request.headers["Create"]
    else: return request.cookies["edit"]


@app.route("/normalized", methods=["GET", "POST"])
def normalized():
    if request.method.lower() == "get":
        return request.args["query"]
    return request.headers["Save"]


@app.route("/sequential", methods=["GET", "POST", "DELETE"])
def sequential():
    if request.method == "GET":
        return request.args["get"]
    if request.method == "POST":
        return request.headers["Post"]
    return request.cookies["delete"]


@app.route("/shared", methods=["GET", "POST"])
def shared():
    args = request.args
    if request.method != "POST":
        return args["preview"]
    return args["confirm"]


@app.route("/key", methods=["GET", "POST"])
def key():
    name = "find" if request.method == "GET" else "save"
    return request.args.get(name)


@app.route("/mapping", methods=["GET", "POST"])
def mapping():
    data = request.args if request.method in ["GET", "HEAD"] else request.cookies
    return data["source"]


@app.route("/expression", methods=["GET", "POST"])
def expression():
    return request.args["list"] if request.method == "GET" else request.headers["Add"]


@app.route("/nested", methods=["GET", "POST", "DELETE"])
def nested():
    if request.method != "GET":
        if request.method == "POST":
            return request.headers["Insert"]
        return request.cookies["remove"]
    return request.args["list"]


@app.route("/pattern", methods=["GET", "POST", "PATCH", "DELETE"])
def pattern():
    match request.method:
        case "GET":
            return request.args["pattern"]
        case "POST" | "PATCH":
            return request.headers["Modify"]
        case _:
            return request.cookies["erase"]


def select_key(data):
    if request.method in ("POST", "PUT"):
        return data["update"]
    return data["show"]


@app.route("/helper", methods=["GET", "POST"])
def helper():
    return select_key(request.args)


@app.route("/argument", methods=["GET", "POST"])
def argument():
    return request.args.get("index" if request.method == "GET" else "write")
