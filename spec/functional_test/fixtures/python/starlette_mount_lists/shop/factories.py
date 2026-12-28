from starlette.routing import Mount, Route

from shop import leaf


async def h(request):
    pass


# An unrelated use of the name the lists of `first` and `second` have.
def count(routes):
    return len(routes)


def first():
    routes = [Route("/first_own", h), *leaf.first_leaf]
    return Mount("/first", routes=routes)


def second():
    routes = [Route("/second_own", h)] + leaf.second_leaf
    return Mount("/second", routes=routes)


def plain():
    return Mount("/shared1", routes=leaf.shared)


def composed():
    return Mount("/shared2", routes=[*leaf.shared, *leaf.shared_b])


def table():
    return [*leaf.tabled, Mount("/table", routes=leaf.tabled)]
