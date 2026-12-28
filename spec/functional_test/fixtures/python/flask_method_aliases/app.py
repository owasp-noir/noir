from flask import Flask, request

app = Flask(__name__)


@app.route("/alias", methods=["GET", "POST"])
def alias():
    verb = request.method
    if verb == "GET":
        return request.args["page"]
    return request.cookies["create"]


@app.route("/copy", methods=["GET", "POST", "PUT"])
def copy():
    method = request.method
    verb = method
    key = "read" if verb == "GET" else "write"
    return request.args[key]


@app.route("/normalized", methods=["GET", "POST"])
def normalized():
    method = request.method.lower()
    if "post" == method:
        return request.form["title"]
    return request.headers["View"]


@app.route("/remapped", methods=["GET", "POST"])
def remapped():
    method = request.method
    method = method.lower()
    return request.args.get("find" if method == "get" else "save")


@app.route("/flag", methods=["GET", "POST"])
def flag():
    reading = request.method == "GET"
    data = request.args if reading else request.cookies
    return data["lang"]


@app.route("/negated", methods=["GET", "POST", "PATCH"])
def negated():
    writing = request.method in ("POST", "PATCH")
    if not writing:
        return request.args["list"]
    return request.headers["Version"]


@app.route("/group", methods=["GET", "POST", "PUT"])
def group():
    updates = {"PUT", "POST"}
    if request.method in updates:
        return request.headers["Update"]
    return request.args["limit"]


@app.route("/literal", methods=["GET", "POST"])
def literal():
    read = "GET"
    if request.method != read:
        return request.cookies["draft"]
    return request.args["published"]


@app.route("/combine", methods=["GET", "POST", "DELETE"])
def combine():
    method = request.method
    read = method == "GET"
    create = method == "POST"
    if read or create:
        return request.args["active"]
    return request.headers["Remove"]


@app.route("/cases", methods=["GET", "POST", "DELETE"])
def cases():
    method = request.method
    match method:
        case "GET":
            return request.args["items"]
        case "POST":
            return request.cookies["draft"]
        case _:
            return request.headers["Confirm"]


@app.route("/nested", methods=["GET", "POST", "PUT"])
def nested():
    method = request.method
    key = "find" if method == "GET" else "add" if method == "POST" else "edit"
    return request.args[key]


@app.route("/multiline", methods=["GET", "POST"])
def multiline():
    key = (
        "query"
        if request.method == "GET"
        else "submit"
    )
    return request.args.get(key)


@app.route("/branch", methods=["GET", "POST", "PUT"])
def branch():
    if request.method == "GET":
        return request.args["term"]
    else:
        add = request.method == "POST"
    return request.headers["New"] if add else request.cookies["edit"]


def select(data):
    verb = request.method
    if verb in ["POST", "PATCH"]:
        return data["modify"]
    return data["show"]


@app.route("/helper", methods=["GET", "PATCH"])
def helper():
    return select(request.args)


@app.route("/rebound", methods=["GET", "POST"])
def rebound():
    method = request.method
    first = method
    method = "POST"
    if first == method:
        return request.cookies["created"]
    return request.args["preview"]
