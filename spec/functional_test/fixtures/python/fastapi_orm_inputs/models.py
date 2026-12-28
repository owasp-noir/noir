from sqlalchemy import Column, Integer, String
from sqlalchemy.orm import DeclarativeBase, Mapped, declared_attr, mapped_column, synonym

from typespec import identifier_type


class Base(DeclarativeBase):
    pass


class Ticket(Base):
    __tablename__ = "tickets"

    id = Column(Integer, primary_key=True)
    priority = Column(Integer)
    label = Column("title", String(40))
    queue = Column(name="queue_name", type_=String)
    external = Column(identifier_type())
    owner: Mapped[str] = mapped_column("assignee")
    _status = Column("state", String)
    group: Mapped[str] = mapped_column()

    @declared_attr
    def status(cls):
        return synonym("_status")
