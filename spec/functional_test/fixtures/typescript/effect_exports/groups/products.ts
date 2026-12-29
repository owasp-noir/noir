import { HttpApiEndpoint, HttpApiGroup } from "effect/http-api"
import { Schema } from "effect"
import * as Pagination from "../page.js"

const Filter = Schema.Struct({ ...Pagination.page(Schema.String).fields, search: Schema.String })
export const Products = HttpApiGroup.make("items")
  .add(HttpApiEndpoint.get("list", "/", { query: Filter }))
  .prefix("/items")
