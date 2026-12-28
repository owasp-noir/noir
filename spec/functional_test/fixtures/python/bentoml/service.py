import bentoml as b
from bentoml import task as queued


def normalize(text):
    return text.lower()


@b.service(path_prefix="/v1")
class Model:
    @b.api
    def predict(self, text: str, ctx: b.Context) -> str:
        return normalize(text)

    @queued(route="/batch")
    async def process(self, items: list[str]) -> list[str]:
        return items
