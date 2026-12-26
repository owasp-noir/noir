from fastapi import FastAPI
from a2wsgi import WSGIMiddleware
from legacy import app as old
import legacy
import pages

api = FastAPI()
api.mount("/first", WSGIMiddleware(old))
api.mount("/second", WSGIMiddleware(legacy.app))
api.mount("/site", pages.app)
