import conf
from tornado.web import Application, RequestHandler, url

# Set before table.py reads it.
conf.LIVE = "/live"
setattr(conf, "LATE", "/live")
from table import all_routes


class Users(RequestHandler):
    def get(self):
        self.write("users")

    def post(self):
        self.write("created")


class User(RequestHandler):
    def get(self, uid):
        self.write(uid)


API_PREFIX = "/api/v1"
app = Application([
    (r"/plain", Users),
    (API_PREFIX + r"/users", Users),
    url(API_PREFIX + r"/users/(\d+)", User),
])
app.add_handlers(".*", all_routes())
