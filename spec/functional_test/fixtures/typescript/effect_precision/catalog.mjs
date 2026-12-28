import { HttpApi, HttpApiEndpoint as E, HttpApiGroup as Group } from "effect/http-api"
import { Schema } from "effect"

const { get: read, delete: remove } = E
const save = E.post
const update = E.make("PATCH")
const catalog = [
  read("list", "/items", { query: { page: Schema.String } }),
  save("create", "/items", { payload: Schema.Struct({ title: Schema.String }) }),
]
const edit = [
  ...catalog,
  remove("remove", "/obsolete"),
  update("update", "/update"),
  E["head"]("exists", "/exists"),
  E.query("search", "/search"),
]
const items = Group.make("items").add(...edit).prefix("/catalog")
const child = HttpApi.make("child").add(items).prefix("/v1")
export const api = HttpApi.make("root").addHttpApi(child).prefix("/api")
