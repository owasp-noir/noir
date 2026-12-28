import { HttpApi, HttpApiEndpoint, HttpApiGroup, HttpApiSchema } from "@effect/platform"
import { get as read } from "@effect/platform/HttpApiEndpoint"
import { Schema } from "effect"

const get = HttpApiEndpoint.get
const account = HttpApiSchema.param("account", Schema.NumberFromString)
const group = HttpApiGroup.make("invoices")
  .add(read("find", "/invoices"))
  .add(get("detail")`/invoices/${account}`)
  .add(HttpApiEndpoint.del("remove")`/remove/${HttpApiSchema.param("invoice", Schema.String)}`)
  .add(HttpApiEndpoint.get("part")`/parts/${Schema.String}/${Schema.NumberFromString}`)
const nested = HttpApi.make("inner").add(group).prefix("/v3")
export const api = HttpApi.make("outer").addHttpApi(nested).prefix("/app")
