from django.http import HttpResponse


def about(request):
    return HttpResponse("about")


def team(request):
    return HttpResponse("team")


def page(request):
    return HttpResponse("page")


def alpha(request):
    return HttpResponse("alpha")


def beta(request):
    return HttpResponse("beta")


def gamma(request):
    return HttpResponse("gamma")
