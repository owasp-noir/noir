from starlette.routing import Route


async def invoices(request):
    pass


routes = [Route("/invoices", invoices)]
