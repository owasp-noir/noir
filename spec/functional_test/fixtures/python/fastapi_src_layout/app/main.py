# Run with PYTHONPATH=.:src, `uvicorn app.main:app`: `acme` lives under
# `src/`, not next to `app/`, and is imported by its absolute dotted path.
from fastapi import FastAPI

from acme.platform.api.routers import invoices
from acme.platform.api.routers.orders import router as orders_router

app = FastAPI()
app.include_router(orders_router, prefix="/orders")
app.include_router(invoices.router, prefix="/invoices")
