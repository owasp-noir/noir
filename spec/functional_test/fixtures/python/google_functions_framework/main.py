import functions_framework as ff
from functions_framework import http as serve

@ff.http
def hello_world(req):
    lang = req.headers.get("X-Lang")
    return greet(req.args.get("name"), lang)

@serve
def create_user(request):
    data = request.get_json(silent=True)
    return save(data["email"], request.cookies.get("session"))

@ff.cloud_event
def on_upload(event):
    return save(event.data)

class Helper:
    @ff.http
    def not_a_target(self):
        pass

@other.http
def unrelated(request):
    pass

if False:
    @ff.http
    def disabled(request):
        pass
