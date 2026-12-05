from flask.views import MethodView


class DeepView(MethodView):
    def get(self):
        return 'deep'

    def put(self):
        return 'replaced'
