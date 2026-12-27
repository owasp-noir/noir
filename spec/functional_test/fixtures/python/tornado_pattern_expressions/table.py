import os

import conf
import conf as settings
import other
from conf import BASE, DERIVED, GROWN, LATE, LIVE
from conf import BASE as ALIAS
from handlers import Item, Page
from other import other_handlers
from rebound import rebound_handlers

PREFIX = "/v1"
VERSION = "/v9"
ITEM_ID = r"(?P<item_id>\d+)"
ADMIN = PREFIX + "/admin"
BARE = "/bare/name"
SEGMENT = "seg"
EVENT = "user.created"
ENV = os.environ.get("ENV_PREFIX", "/env")
TWICE = "/first"
TWICE = "/second"
MAYBE = "/off"
if ENV:
    MAYBE = "/on"

module_handlers = [
    (BASE + r"/tuple", Page),
    (ALIAS + r"/alias", Page),
    (f"{ALIAS}/alias-f", Page),
    ("%s/alias-pct" % ALIAS, Page),
    (conf.BASE + r"/dotted", Page),
    (f"{conf.BASE}/dotted-f", Page),
    (DERIVED + r"/cross", Page),
    (
        (PREFIX + VERSION)
        + r"/chain",
        Page,
    ),
    (ADMIN + r"/derived", Page),
    (BARE, Page),
    (r"/middle/" + ITEM_ID + r"/edit", Item),
    (r"/adjacent" r"/(\d+)", Item),
    (PREFIX + r"/pct/%s" % ITEM_ID, Item),
    (PREFIX + f"/fstr/{SEGMENT}", Page),
    (f"{PREFIX}/known-f", Page),
    # No certain value: a `+` pattern is left out, a literal keeps a placeholder.
    (ENV + r"/environ", Page),
    (os.environ["P"] + r"/environ-call", Page),
    (TWICE + r"/twice", Page),
    (MAYBE + r"/maybe", Page),
    (f"{MAYBE}/maybe-f", Page),
    (GROWN + r"/grown", Page),
    (f"{GROWN}/grown-f", Page),
    (EVENT, Page),
    # app.py sets these names on a module.
    (conf.LIVE + r"/live", Page),
    (settings.LIVE + r"/live-alias", Page),
    (LIVE + r"/live-imported", Page),
    (LATE + r"/late", Page),
    (f"{conf.LIVE}/live-f", Page),
    (f"{settings.LIVE}/live-alias-f", Page),
    (other.LIVE + r"/dotted", Page),
]


def alpha():
    prefix = "/alpha"
    handlers = [(prefix + r"/local", Page)]
    return handlers


def beta():
    prefix = "/beta"
    handlers = [(prefix + r"/local", Page)]
    return handlers


def shadow():
    PREFIX = "/shadow"
    handlers = [
        (PREFIX + r"/shadowed", Page),
        (f"{PREFIX}/shadowed-f", Page),
        ("%s/shadowed-pct" % PREFIX, Page),
    ]
    return handlers


def with_param(PREFIX):
    handlers = [
        (PREFIX + r"/param", Page),
        (f"{PREFIX}/param-f", Page),
    ]
    return handlers


def in_loop():
    routes = []
    for PREFIX in ("/x", "/y"):
        handlers = [(PREFIX + r"/loop", Page)]
        routes += handlers
    return routes


class Table:
    def __init__(self):
        self.prefix = "/selfattr"
        self.handlers = [
            (self.prefix + r"/attr", Page),
            (PREFIX + r"/class-init", Page),
        ]


def all_routes():
    return (module_handlers + other_handlers + rebound_handlers + alpha() + beta() + shadow()
            + with_param("/mounted") + in_loop() + Table().handlers)
