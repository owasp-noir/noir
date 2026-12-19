from fastapi import FastAPI
from pydantic import BaseModel

app = FastAPI()


class Report(BaseModel):
    locale: str = "en"


@app.post("/reports")
def create_report(report: Report):
    return report


@app.get("/status")
def status():
    return "ok"


@app.get("/archive")
def archive():
    return []
