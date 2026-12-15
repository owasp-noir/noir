from flask import Flask

app = Flask(__name__)


@app.route("/public/v1/books")
def books():
    return []
