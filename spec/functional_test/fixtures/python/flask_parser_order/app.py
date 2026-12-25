from flask import Flask
from flask_restful import reqparse

app = Flask(__name__)

parser = reqparse.RequestParser()
parser.add_argument("term", location="args")
page = parser.copy()
parser.add_argument("late", location="args")
page.add_argument(name="cursor", location="args")


@app.get("/parser-snapshot")
def snapshot():
    return page.parse_args()


@app.get("/parser-string")
def string_only():
    return "parser.parse_args()"


@app.get("/parser-space")
def space():
    return parser.parse_args ()


@app.get("/parser-alias")
def alias():
    local = parser
    return local.parse_args()


@app.post("/parser-local")
def local_parser():
    data = reqparse.RequestParser()
    data.add_argument(name="email", location=("json", "form"))
    parsed = data.parse_args()
    data.add_argument("after", location="json")
    return parsed


class OtherParser:
    def parse_args(self):
        return {}


@app.get("/parser-shadow")
def shadow():
    parser = OtherParser()
    return parser.parse_args()


@app.get("/parser-copied")
def copied():
    child = page.copy()
    child.add_argument("limit", location="args")
    return child.parse_args()


@app.get("/parser-replace")
def replace():
    data = reqparse.RequestParser()
    data.add_argument("old", location="args")
    data = reqparse.RequestParser()
    data.add_argument("new", location="args")
    return data.parse_args()


@app.get("/parser-mutation")
def parser_mutation():
    local = parser
    local.add_argument("temporary", location="args")
    return parser.parse_args()


@app.get("/parser-isolation")
def parser_isolation():
    return parser.parse_args()


@app.get("/parser-location")
def parser_location():
    data = reqparse.RequestParser()
    data.add_argument("dynamic", location=choose_location())
    data.add_argument("language", location=["headers", "args"])
    return data.parse_args()


@app.get("/parser-nested")
def parser_nested():
    def unrelated():
        return page.parse_args()

    return "ok"


def registered():
    return page.parse_args()


app.add_url_rule("/parser-registered", view_func=registered)
