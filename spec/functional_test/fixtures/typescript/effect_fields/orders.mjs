import { HttpApiEndpoint } from "@effect/platform"
import { Schema as S } from "effect"

const Customer = S.Struct({
  id: S.propertySignature(S.String).pipe(S.fromKey("customer_id")),
  name: S.String,
  internal: S.Boolean
})
const Headers = S.Struct({ tenant: S.fromKey(S.propertySignature(S.String), "x-tenant") })
class Order extends S.TaggedClass()("Order", {
  ...Customer.omit("internal").fields,
  quantity: S.Number
}) {}

export const endpoints = [
  HttpApiEndpoint.post("place", "/orders").setHeaders(Headers).setPayload(Order),
  HttpApiEndpoint.post("lookup", "/orders/lookup").setPayload(Customer.pick("id")),
  HttpApiEndpoint.post("preview", "/orders/preview")
    .setPayload(S.Struct({ ...Customer.fields, id: S.String }).pipe(S.omit("internal")))
    .setUrlParams(S.Struct({ sort: S.String, debug: S.String }).pipe(S.pick("sort")))
]
