import { HttpApiEndpoint as E, HttpApiGroup, HttpApiSchema } from "effect/http-api"
import { Schema } from "effect"

const paging = { query: { page: Schema.String } }
const headers = { "x-tenant": Schema.String }
const Product = Schema.Struct({ title: Schema.String })

export const Products = HttpApiGroup.make("products")
  .add(
    E.get("find", "/products/:sku", {
      ...paging,
      headers,
      params: { sku: Schema.String },
      success: Product,
    }),
    E.post("create", "/products", { payload: Product, headers }),
    E.post("submit", "/submit", { payload: { email: Schema.String } }),
    E.make("PATCH")("update", "/products/:sku", {
      params: { sku: Schema.String },
      payload: Product.pipe(HttpApiSchema.asFormUrlEncoded()),
    }),
    E.delete("remove", "/products/:sku", { params: { sku: Schema.String } }),
  )
  .prefix("/v4")

function unrelated(E: { get(name: string, path: string): unknown }) {
  return E.get("fake", "/shadow")
}
