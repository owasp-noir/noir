from fastapi import FastAPI
from adapters import make as catalog
from adapters import loop, maybe

app = FastAPI()
app.include_router(catalog("/books"), prefix="/api")
app.include_router(catalog(section="/games"), prefix="/v2")
app.include_router(catalog(), prefix="/default")
app.include_router(loop(), prefix="/cycle")
app.include_router(maybe(), prefix="/unknown")
