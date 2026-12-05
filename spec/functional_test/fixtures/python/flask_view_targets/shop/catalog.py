from flask import Blueprint
from shop import resources

catalog_bp = Blueprint('catalog', __name__, url_prefix='/catalog')
east_bp = Blueprint('east', __name__, url_prefix='/east')
west_bp = Blueprint('west', __name__, url_prefix='/west')


# The router is the helper's parameter: each call serves the rule on the
# blueprint it passes, under that blueprint's url_prefix.
def register_item(bp, name):
    bp.add_url_rule(f'/{name}/<int:id>', view_func=resources.OrderAPI.as_view(f'{name}-item'))


for name in ['books', 'games']:
    register_item(catalog_bp, name)


# The same helper parameter name, a different blueprint at each call.
def mount(router, name):
    router.add_url_rule(f'/things/{name}', view_func=resources.SyncView.as_view(f'thing_{name}'))


mount(east_bp, 'red')
mount(west_bp, 'blue')


# One call passes a router read from its caller's parameter: which
# blueprint serves the rule is not known, so it stays unresolved.
def attach(bp, name):
    bp.add_url_rule(f'/attached/{name}', view_func=resources.SyncView.as_view(f'attached_{name}'))


attach(catalog_bp, 'one')


def install(target):
    attach(target, 'two')
