from fastapi import FastAPI
from pydantic import BaseModel

app = FastAPI()


class Request(BaseModel):
    headers: dict[str, str]
    command: str


@app.post("/model")
def model(payload: Request):
    return payload.command, payload.headers.get("internal")
