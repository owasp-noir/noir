from tornado.web import RequestHandler


class Page(RequestHandler):
    def get(self):
        self.write(self.request.path)


class Item(RequestHandler):
    def get(self, item_id):
        self.write(item_id)
