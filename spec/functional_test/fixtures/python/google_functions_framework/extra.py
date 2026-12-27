import functions_framework

@functions_framework.http
def submit(request):
    return request.form["title"]

functions_framework = other

@functions_framework.http
def ignored(request):
    pass
