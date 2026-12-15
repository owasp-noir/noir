from flask import Flask

app = Flask(__name__)


@app.route("/public/books")
def books():
    return []
