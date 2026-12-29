from flask import request


def select(data, key):
    return data.get(key)


def headers():
    return dict(request.headers)


def inner():
    if request.method == "GET":
        return request.args.get("page")
    return request.form.get("title")


def middle():
    return inner()


def discarded():
    return request.args.get("old")


discarded = lambda: None
