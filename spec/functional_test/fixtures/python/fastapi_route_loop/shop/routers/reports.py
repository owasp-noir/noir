from fastapi import APIRouter

from shop.views import daily, monthly

router = APIRouter()

REPORT_ROUTES = [("/daily", daily, ["GET"]), ("/monthly", monthly, ["POST"])]
for path, endpoint, methods in REPORT_ROUTES:
    router.add_api_route(path, endpoint, methods=methods)
