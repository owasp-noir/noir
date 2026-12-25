import json

from flask import Flask, request

app = Flask(__name__)


@app.get("/binding-order")
def binding_order():
    values = {"local": 1}
    earlier = values.get("local")
    values = request.args
    return str((earlier, values.get("q")))


@app.post("/binding-switch")
def binding_switch():
    values = request.args
    key = values["search"]
    values = request.form
    return key, values.get("name")


@app.get("/binding-copy")
def binding_copy():
    query = request.args
    snapshot = query.copy( )
    query = {}
    return snapshot.getlist("tag"), query.get("internal")


@app.get("/binding-\x72equest")
def binding_request():
    req = request
    return req.cookies.get("sid"), req.headers["X-\u0054oken"]


@app.post("/binding-factory")
def binding_factory():
    payload = (request) . get_json(silent=True) or {}
    saved = payload
    payload = {}
    return saved["email"], payload.get("local")


@app.post("/binding-nested")
def binding_nested():
    profile = request.get_json().get("profile", {})
    return profile.get("private")


@app.post("/binding-json-writes")
def binding_json_writes():
    data = request.get_json()
    data["generated"] = True
    del data["removed"]
    return data["amount"]


@app.post("/binding-decode")
def binding_decode():
    incoming = request
    body = json.loads(s=incoming.get_data(as_text=True))
    other = body
    body = {}
    return other.get("total"), body.get("local")


@app.post("/binding-inline")
def binding_inline():
    return json.loads(request.data)["title"]


@app.post("/binding-to-dict")
def binding_to_dict():
    form = request.form
    values = form.to_dict(flat=False)
    return values["names"], request.args.to_dict().get("limit")


@app.post("/binding-conversion")
def binding_conversion():
    nested = request.form.to_dict().get("record", {})
    return nested.get("irrelevant")


@app.get("/binding-scope")
def binding_scope():
    args = request.args

    def inner(args):
        return args.get("private")

    return args.get("page"), inner({})


@app.post("/binding-branches")
def binding_branches():
    if request.args.get("mode"):
        data = request.form
    else:
        data = request.get_json()
    return data["token"]


@app.get("/binding-walrus")
def binding_walrus():
    return (q := request.args).get("limit"), q["offset"]


def read_filter():
    source = request
    values = source.args
    return values["filter"]


@app.get("/binding-helper")
def binding_helper():
    return read_filter()


def require_fields(data, fields):
    for field in fields:
        if field not in data:
            raise ValueError(field)


@app.post("/binding-required")
def binding_required():
    body = request.get_json()
    saved = body
    require_fields(saved, ("username", "realm"))
    body = {"generated": True}
    require_fields(body, ("generated",))
    return "ok"


@app.post("/binding-direct-helper")
def binding_direct_helper():
    require_fields(request.get_json(silent=True), ("user", "group"))
    return "ok"


@app.post("/binding-dynamic")
def binding_dynamic():
    example = "request.get_json().get('quoted')"
    body = json.loads('{"local": true}')
    return example, body.get("local"), request.get_json().get(example.lower())


def registered_filter():
    return read_filter()


app.add_url_rule("/binding-registered", view_func=registered_filter)
