import sys

import conf
from tornado.web import Application, RequestHandler


class Page(RequestHandler):
    def get(self):
        self.write(self.request.path)


OWN = "/orig"
KNOWN = "/known"


def override(module, values):
    for name, value in values.items():
        setattr(module, name, value)


override(conf, {"BASE": "/new"})
override(sys.modules[__name__], {"OWN": "/new"})
app = Application([
    (r"/plain", Page),
    (conf.BASE + r"/dotted", Page),
    (f"{conf.BASE}/dotted-f", Page),
    (OWN + r"/own", Page),
    (f"{KNOWN}/known-f", Page),
])
