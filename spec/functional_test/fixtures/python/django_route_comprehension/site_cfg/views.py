from django.http import HttpResponse


def home(request):
    return HttpResponse("home")


def docs(request):
    return HttpResponse("docs")


def blog(request):
    return HttpResponse("blog")
