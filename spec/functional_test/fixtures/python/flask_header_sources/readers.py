from flask import request


class HeaderMap(dict):
    pass


class Filtered(dict):
    def __init__(self, source):
        super().__init__({"internal": "local"})


def headers():
    data = dict(request.headers.items())
    return HeaderMap(data.items())


def queries():
    return dict(request.args.items())


def copy_with_defaults():
    data = dict(request.headers)
    data["X-Local"] = "fixed"
    return data


def local_only():
    return Filtered(request.headers)


def read(data):
    return data.get("X-Passed")


def identity():
    return request.authorization


def agent(req):
    return req.user_agent
