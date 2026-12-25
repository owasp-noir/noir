import json

from quart import Quart, request

app = Quart(__name__)


@app.post("/quart-json-alias")
async def decoded_alias():
    body = json.loads(await request.data)
    saved = body
    body = {}
    return saved["token"], body.get("local")


@app.post("/quart-json-get-data")
async def decoded_get_data():
    return json.loads(s=await request.get_data(as_text=True))["title"]


@app.post("/quart-json-string")
async def decoded_string():
    example = json.loads('{"example": "request.data"}')
    return example["example"]


@app.post("/quart-json-rebind")
async def decoded_rebind():
    values = {}
    earlier = values.get("local")
    values = json.loads(await request.data)
    return earlier, values["kind"]
