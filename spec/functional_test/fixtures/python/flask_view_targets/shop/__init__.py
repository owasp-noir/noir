from flask import Flask
from flask.views import View

app = Flask(__name__)

from shop import resources  # noqa: E402
import shop.extra.views  # noqa: E402


class PingView(View):
    methods = ['GET', 'POST']

    def dispatch_request(self):
        return 'pong'


# Same-file class, read by name as before.
app.add_url_rule('/ping', view_func=PingView.as_view('ping'))

# View classes named through the module that declares them.
app.add_url_rule('/orders/<int:id>', view_func=resources.OrderAPI.as_view('order'))
app.add_url_rule('/health', view_func=resources.HealthView.as_view('health'))
app.add_url_rule('/deep', view_func=shop.extra.views.DeepView.as_view('deep'))

# A function view stays a function view.
app.add_url_rule('/status', view_func=resources.status)


def mount_api(app, model, slug):
    view = resources.RecordAPI.as_view(f'{slug}-record', model)
    app.add_url_rule(f'/v1/{slug}/<int:id>', view_func=view)


for model, slug in [('Invoice', 'invoices'), ('Receipt', 'receipts')]:
    mount_api(app, model, slug)


from shop import registry  # noqa: E402
from shop.registry import bind_tag as tag_route  # noqa: E402

registry.setup(app)
registry.bind_named(app, 'gamma')
tag_route(app, 'beta')


# The issue's helper: a table whose first column holds bare class names.
class User:
    pass


class Story:
    pass


def register_api(app, model, name):
    item = resources.RecordAPI.as_view(f'{name}-item', model)
    app.add_url_rule(f'/api/{name}/<int:id>', view_func=item)


for model, name in [(User, 'users'), (Story, 'stories')]:
    register_api(app, model, name)


from shop import catalog  # noqa: E402

app.register_blueprint(catalog.catalog_bp)
app.register_blueprint(catalog.east_bp)
app.register_blueprint(catalog.west_bp)
