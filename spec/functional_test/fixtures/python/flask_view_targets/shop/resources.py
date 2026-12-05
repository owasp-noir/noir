from flask.views import MethodView, View


class OrderAPI(MethodView):
    def get(self, id):
        return 'order'

    def delete(self, id):
        return 'deleted'


class HealthView(View):
    methods = ['GET', 'POST']

    def dispatch_request(self):
        return 'healthy'


class RecordAPI(MethodView):
    def __init__(self, model):
        self.model = model

    def get(self, id):
        return self.model

    def delete(self, id):
        return self.model


class TaskAPI(MethodView):
    def get(self):
        return 'task'

    def patch(self):
        return 'patched'

    def post(self):
        return 'created'


class SyncView(View):
    methods = ['GET', 'PUT']

    def dispatch_request(self):
        return 'synced'


def status():
    return 'ok'
