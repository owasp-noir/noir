import dev as env
from dev import HOST
from handlers import Page
from pkg import conf, routes
from pkg.routes import ROOT

LOCAL = "/dev"
SHOWN = "/shown"


def load():
    global env, HOST, LOCAL
    import prod as env
    from prod import HOST
    from prod import HOST as LOCAL


def show():
    global SHOWN
    return SHOWN


load()
rebound_handlers = [
    # load() binds these to prod.py's values.
    (env.HOST + r"/global-module", Page),
    (HOST + r"/global-import", Page),
    (LOCAL + r"/global", Page),
    (f"{LOCAL}/global-f", Page),
    (f"{SHOWN}/global-read-f", Page),
    # pkg/__init__.py binds conf to another module, and leaves routes alone.
    (conf.HOST + r"/package-name", Page),
    (routes.ROOT + r"/package-module", Page),
    (ROOT + r"/package-import", Page),
]
