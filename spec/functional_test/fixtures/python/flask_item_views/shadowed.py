from flask import Flask, request
from models import dict

app = Flask(__name__)


@app.get("/views/shadowed")
def shadowed():
    return dict(request.args).get("ghost")
