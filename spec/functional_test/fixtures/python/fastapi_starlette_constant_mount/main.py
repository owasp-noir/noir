from fastapi import APIRouter, FastAPI

from prefixes import MOUNTED, PREFIX, UNREAD
from routes import included, mounted, unread

parent = APIRouter()
parent.include_router(included, prefix=PREFIX)
parent.include_router(unread, prefix=UNREAD)
app = FastAPI()
app.include_router(parent, prefix="/org")
app.mount(MOUNTED, mounted)
