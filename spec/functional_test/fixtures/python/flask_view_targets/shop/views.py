from flask.views import MethodView


class B(MethodView):
    def get(self):
        return 'b'

    def delete(self):
        return ''
