from flask import Flask
from shop import views

app = Flask(__name__)


# The loop stops after its first item: the rule stays raw.
for w in ['w1', 'w2']:
    app.add_url_rule(f'/brk/{w}', view_func=views.B.as_view(f'b_{w}'))
    break


def reg(app, n):
    app.add_url_rule(f'/init/{n}', view_func=views.B.as_view(f'i_{n}'))


# The call site's loop leaves after its first item: the rule stays raw.
def init():
    for n in ['i1','i2']:
        reg(app, n)
        if n == 'i1':
            break
