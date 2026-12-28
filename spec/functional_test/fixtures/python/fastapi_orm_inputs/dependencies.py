from typing import Annotated

from fastapi import Depends, Header, Query

from models import Ticket


def search(column, alias=None, blank=False):
    alias = alias or column.name
    marker = Query(alias=alias, default="") if blank else Query(alias=alias)

    def extract(value: str = marker):
        return value

    return extract


def header(column):
    def extract(value: str = Header(alias=column.name)):
        return value

    return extract


def renamed(column):
    key = column.name

    def extract(value: str = Query(alias=key)):
        return value

    return extract


Group = Annotated[str, Depends(search(Ticket.group))]
Status = Annotated[str, Depends(search(Ticket.status))]
