from django.views.generic import RedirectView


# A base in another file that limits the verbs its subclasses serve.
class SafeRedirect(RedirectView):
    http_method_names = ["get"]
    url = "/"
