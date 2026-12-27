from flask import Flask, request
from common import CLIENT as CLIENT_KEY, read_session, read_value

app = Flask(__name__)
PAGE = "page"


def search(values):
    return values.get("term")


def lookup(data, key):
    return data[key]


def relay(data, key):
    return read_value(data, key)


def local_reader():
    return request.args.get("hidden")


def replace(data):
    data = {}
    return data.get("local")


def read_method(data):
    if request.method == "POST":
        return data.get("post")
    return data.get("other")


@app.get("/inputs/positional")
def handle_positional():
    return search(request.args)


@app.post("/inputs/form")
def handle_form():
    return search(values=request.form)


@app.get("/inputs/alias")
def handle_alias():
    query = request.args
    return search(query)


@app.get("/inputs/repeated")
def handle_repeated():
    return search(request.args), search(request.headers)


@app.get("/inputs/keyword")
def handle_keyword():
    return lookup(key="X-Id", data=request.headers)


@app.get("/inputs/key")
def handle_key():
    key = "lang"
    return lookup(request.args, key)


@app.post("/inputs/json")
def handle_json():
    return lookup(request.get_json(silent=True), "amount")


@app.get("/inputs/wrapped")
def handle_wrapped():
    return relay(request.args, "sort")


@app.get("/inputs/import")
def handle_import():
    return read_session(request.cookies)


@app.get("/inputs/import-key")
def handle_import_key():
    return request.headers.get(CLIENT_KEY)


@app.get("/inputs/constant")
def handle_constant():
    return request.args[PAGE]


@app.get("/inputs/import-forward")
def handle_import_forward():
    return read_value(request.headers, CLIENT_KEY)


@app.get("/inputs/shadow-key")
def handle_shadow_key():
    PAGE = "local"
    return request.args.get(PAGE)


@app.get("/inputs/unknown")
def handle_unknown():
    return lookup(request.args, compute())


@app.get("/inputs/replace")
def handle_replace():
    return replace(request.headers)


@app.get("/inputs/inactive")
def handle_inactive():
    if False:
        return local_reader()
    return ""


@app.get("/inputs/after-return")
def handle_after_return():
    return ""
    local_reader()


@app.get("/inputs/shadow-helper")
def handle_shadow_helper():
    local_reader = lambda: ""
    return local_reader()


@app.get("/inputs/nested")
def handle_nested():
    def inner():
        return local_reader()
    return ""


@app.get("/inputs/direct")
def handle_direct():
    return local_reader()


@app.get("/inputs/copy")
def handle_copy():
    values = request.args.copy()
    values["term"] = "local"
    return search(values)


@app.get("/inputs/copy-read")
def handle_copy_read():
    values = request.args.copy()
    values["other"] = 1
    return search(values)


@app.get("/inputs/snapshot")
def handle_snapshot():
    values = request.args
    result = search(values)
    values = {}
    return result


@app.get("/inputs/rebound")
def handle_rebound():
    values = request.args
    values = {}
    return search(values)


@app.get("/inputs/choice")
def handle_choice():
    values = request.args if request.args.get("mode") else request.headers
    return search(values)


@app.get("/inputs/update")
def handle_update():
    data = dict(request.args)
    data.update({"fixed": 1})
    return data.get("fixed"), data.get("live")


@app.get("/inputs/update-kw")
def handle_update_kw():
    data = request.args.to_dict()
    data.update(internal=True)
    return data.get("internal")


@app.get("/inputs/update-alias")
def handle_update_alias():
    data = dict(request.args)
    other = data
    other.update({"internal": 1})
    return data.get("internal")


@app.get("/inputs/guarded")
def handle_guarded():
    data = dict(request.args)
    if request.args.get("mode"):
        data.update(internal=True)
    return data.get("internal")


@app.get("/inputs/delete")
def handle_delete():
    data = dict(request.args)
    del data["local"]
    return data.get("local")


@app.get("/inputs/clear")
def handle_clear():
    data = dict(request.args)
    data.clear()
    return data.get("gone")


@app.get("/inputs/merge")
def handle_merge():
    data = dict(request.args)
    data.update(request.headers)
    return data.get("id")


@app.get("/inputs/method")
def handle_method():
    return read_method(request.args)


@app.get("/inputs/multi-key")
def handle_multi_key():
    return lookup(request.args, "limit"), lookup(request.args, "offset")


@app.get("/inputs/unused")
def handle_unused():
    return search({})
