from flask import Flask, request
import labels as keys
from labels import NAME as USER, query as lookup, header, combine, fixed

app = Flask(__name__)
PREFIX = "local_"
SORT = "sort"


def local(part):
    return PREFIX + part


def read(data, key):
    return data[key]


@app.get("/module")
def module():
    return request.args[keys.PAGE]


@app.get("/getter")
def getter():
    return request.cookies.get(keys.NAME)


@app.get("/alias")
def alias():
    key = USER
    return request.args[key]


@app.get("/dotted")
def dotted():
    key = keys.PAGE
    return request.cookies[key]


@app.get("/sum")
def add():
    return request.args.get(PREFIX + "limit")


@app.get("/format")
def formatted():
    return request.headers[f"X-{keys.TRACE}"]


@app.get("/local")
def join_local():
    prefix = "item_"
    return request.args[prefix + USER]


@app.get("/assigned")
def assigned():
    key = f"{PREFIX}{SORT}"
    return request.args[key]


@app.get("/fixed")
def no_args():
    return request.cookies.get(fixed())


@app.get("/import")
def imported():
    return request.args[lookup("from")]


@app.get("/qualified")
def qualified():
    return request.args.get(keys.query("to"))


@app.get("/keyword")
def keyword():
    return request.headers[header(suffix="Token")]


@app.get("/pair")
def pair():
    return request.args[combine(right=USER, left="display")]


@app.get("/call")
def call():
    key = lookup(SORT)
    return request.args.get(key)


@app.get("/forward")
def forward():
    return read(request.args, lookup("status"))


@app.get("/inner")
def inner():
    return request.args[local("view")]


@app.get("/snapshot")
def snapshot():
    suffix = "first"
    key = lookup(suffix)
    suffix = "second"
    return request.args[key]


@app.get("/shadow")
def shadow():
    SORT = "order"
    return request.args[f"{PREFIX}{SORT}"]
