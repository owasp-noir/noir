from django.http import HttpResponse


def docs(request):
    return HttpResponse("docs")


def blog(request):
    return HttpResponse("blog")
