from quart import Quart, request

app = Quart(__name__)


@app.post("/payload")
async def payload():
    data = (await request.json)
    copied = data
    data = {}
    return copied["name"], data.get("local")


@app.post("/decoded")
async def decoded():
    data = await request.get_json(silent=True)
    copied = data
    data = {}
    return copied["email"], data.get("local")
