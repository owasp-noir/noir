from celery import Celery
from celery import shared_task as task

app = Celery("inventory")


@app.task(name="inventory.index", queue="inventory")
def index(item_id: int, force=False):
    return item_id


@task(name="inventory.refresh", bind=True)
def refresh(self, item_id: int, *, priority=0):
    return item_id


def maintenance():
    pass


app.add_periodic_task(60.0, index.s(123))
