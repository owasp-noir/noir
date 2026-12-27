import conf
from tornado.web import Application, RequestHandler


class Page(RequestHandler):
    def get(self):
        self.write(self.request.path)


class Loader:
    def __init__(self, module):
        self.module = module

    def load(self, values):
        vars(self.module).update(values)


Loader(conf).load({"BASE": "/new"})
# The loop variable is not a part of the string, so the default stays.
USER_BASE = "/user"
for user in ("bob", "al"):
    print(user)
# The server answers /new/dotted and /new/dotted-f, not /orig.
app = Application([
    (r"/plain", Page),
    (conf.BASE + r"/dotted", Page),
    (f"{conf.BASE}/dotted-f", Page),
    (f"{USER_BASE}/kept-f", Page),
])
