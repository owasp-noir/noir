from starlette.routing import Route, Router


async def detail(request):
    return None


included = Router(routes=[Route("/books/{item}", detail)])
mounted = Router(routes=[Route("/news", detail)])
unread = Router(routes=[Route("/drafts", detail)])
