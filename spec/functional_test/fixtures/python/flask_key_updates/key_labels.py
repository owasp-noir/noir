from flask import request

SORT = "old"
TAG = f"{__name__}_tag"
PAGE = "page"
PAGE += "_"
PAGE += "size"


def replace(function):
    return lambda: "session"


@replace
def session_key():
    return request.headers["Discarded"]
