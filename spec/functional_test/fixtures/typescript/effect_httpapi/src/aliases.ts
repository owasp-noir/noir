import { HttpApi, HttpApiEndpoint as Endpoint, HttpApiGroup, HttpApiSchema as Params } from "@effect/platform"
import { Schema } from "effect"

const Products = HttpApiGroup.make("products")
  .add(Endpoint.get("find")`/products/${Params.param("sku", Schema.String)}`)
  .add(Endpoint.post("create", "/products").setPayload(Schema.Struct({ title: Schema.String })))

const Catalog = Products
export const ProductApi = HttpApi.make("products").add(Catalog).prefix("/v2")

function unrelated(Endpoint: { get(name: string, path: string): unknown }) {
  return Endpoint.get("ignored", "/shadow")
}
