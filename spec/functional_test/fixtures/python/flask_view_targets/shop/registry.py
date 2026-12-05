from flask import Blueprint
from shop import resources
from shop.resources import OrderAPI
from shop.resources import TaskAPI as TA

admin_bp = Blueprint('admin_bp', __name__, url_prefix='/admin')
admin_bp.add_url_rule('/orders', view_func=resources.OrderAPI.as_view('admin_orders'), defaults={'id': 0})


# The same variable name bound to a different class in each function.
def bind_first(app):
    view = resources.OrderAPI.as_view('first')
    app.add_url_rule('/first/<int:id>', view_func=view)


def bind_second(app):
    view = resources.SyncView.as_view('second')
    app.add_url_rule('/second', view_func=view)


def bind_named(app, name):
    app.add_url_rule(f'/named/{name}', view_func=resources.TaskAPI.as_view(f'named_{name}'))


# One call passes a value read at runtime: the rule stays unresolved.
def bind_report(app, kind):
    app.add_url_rule(f'/reports/{kind}', view_func=resources.SyncView.as_view(f'report_{kind}'))


# Also called under an import alias elsewhere: the rule stays unresolved.
def bind_tag(app, tag):
    app.add_url_rule(f'/tags/{tag}', view_func=resources.TaskAPI.as_view(f'tag_{tag}'))


def bind_format(app, name):
    app.add_url_rule('/fmt/{}'.format(name), view_func=resources.SyncView.as_view('fmt_' + name))


def bind_concat(app, name):
    app.add_url_rule('/concat/' + name, view_func=resources.SyncView.as_view('concat_' + name))


def report_kinds():
    return ['weekly']


def setup(app):
    app.add_url_rule('/qualified/<int:id>', view_func=resources.OrderAPI.as_view('qualified'))
    app.add_url_rule('/aliased', view_func=TA.as_view('aliased'))
    app.add_url_rule('/plain/<int:id>', view_func=OrderAPI.as_view('plain'))
    app.add_url_rule('/positional', 'positional', resources.SyncView.as_view('positional_view'))
    app.add_url_rule('/override', view_func=resources.SyncView.as_view('override'), methods=['POST'])
    bind_first(app)
    bind_second(app)
    bind_named(app, 'alpha')
    bind_named(app, name='beta')
    bind_report(app, 'daily')
    bind_tag(app, 'alpha')
    for kind in report_kinds():
        bind_report(app, kind)
    bind_format(app, 'f1')
    bind_concat(app, 'c1')
    for color in ('green', 'amber'):
        app.add_url_rule(f'/colors/{color}', view_func=resources.SyncView.as_view(f'color_{color}'))
    for region in report_kinds():
        app.add_url_rule(f'/regions/{region}', view_func=resources.TaskAPI.as_view(f'region_{region}'))
    app.register_blueprint(admin_bp)
