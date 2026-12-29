from faststream import Context
from faststream.kafka import KafkaBroker as Broker
from faststream.nats import NatsBroker
from faststream.rabbit import RabbitBroker, RabbitQueue
from pydantic import BaseModel


class Order(BaseModel):
    item: str
    count: int


kafka = Broker()
rabbit = RabbitBroker()
nats = NatsBroker()
TOPIC = "orders.created"


@kafka.subscriber(TOPIC, "orders.changed", group_id="store")
@kafka.publisher("audit")
async def store(order: Order):
    return order


@rabbit.subscriber(RabbitQueue("receipts"), "orders")
def send(email: str, request_id=Context("request_id")):
    pass


@nats.subscriber(subject="inventory.updated", queue="workers")
def update(sku: str):
    pass
