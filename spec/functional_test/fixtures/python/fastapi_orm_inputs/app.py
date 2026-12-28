from fastapi import Depends, FastAPI
from sqlalchemy import Column, Integer
from sqlalchemy.orm import DeclarativeBase

import models
from dependencies import Group, Status, header, renamed, search
from models import Ticket as Issue

app = FastAPI()


class Base(DeclarativeBase):
    pass


class Local(Base):
    __tablename__ = "local"
    id = Column("local_id", Integer, primary_key=True)


@app.get("/tickets")
def tickets(priority=Depends(search(Issue.priority)), title=Depends(search(Issue.label))):
    return priority, title


@app.get("/queue")
def queue(value=Depends(search(column=Issue.queue))):
    return value


@app.get("/assigned")
def assigned(value=Depends(search(models.Ticket.owner))):
    return value


@app.get("/group")
def grouped(group: Group, status: Status):
    return group, status


@app.get("/override")
def override(value=Depends(search(Issue.label, alias="q"))):
    return value


@app.get("/empty")
def empty(value=Depends(search(Issue.label, alias=""))):
    return value


@app.get("/none")
def none(value=Depends(search(Issue.priority, None))):
    return value


@app.get("/header")
def from_header(value=Depends(header(Issue.label))):
    return value


@app.get("/assigned-name")
def indirect(value=Depends(renamed(Issue.owner))):
    return value


@app.get("/local", dependencies=[Depends(search(Local.id))])
def local():
    return True


@app.get("/identifier")
def identifier(value=Depends(search(Issue.external))):
    return value


EXAMPLE = """
async def registered(ghost: str):
    pass
"""


async def registered(value=Depends(search(Issue.owner))):
    return value


app.add_api_route("/registered", endpoint=registered)
