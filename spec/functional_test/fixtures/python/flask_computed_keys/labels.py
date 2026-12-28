NAME = "name"
PAGE = "page"
PREFIX = "filter_"
TRACE = "Trace"


def fixed():
    return "locale"


def query(suffix):
    return PREFIX + suffix


def header(suffix):
    return f"X-{suffix}"


def combine(left, right):
    return left + "_" + right
