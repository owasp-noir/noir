from fastapi import FastAPI
from flask import Flask, request
from a2wsgi import WSGIMiddleware as Wrap

legacy = Flask(__name__)
app = FastAPI()


@legacy.route("/")
def landing():
    return request.args.get("lang")


@app.get("/health")
def health():
    return {"ok": True}


app.mount("/v1", Wrap(legacy))
app.mount(path="/compat", app=Wrap(legacy))
