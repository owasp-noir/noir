from aiohttp import web

from billing import make_service

root = web.Application()
root.add_subapp("/service", make_service())
