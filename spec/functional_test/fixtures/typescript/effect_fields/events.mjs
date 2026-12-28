import { HttpApiEndpoint } from "effect/http-api"
import { Schema, Struct } from "effect"

const Event = Schema.Struct({ owner: Schema.String, title: Schema.String, internal: Schema.Boolean })
const Public = Event.mapFields(Struct.omit(["internal"]))
const keys = { owner: "owner_id" }

export const endpoints = [
  HttpApiEndpoint.post("submit", "/events/submit", { payload: Public.fields }),
  HttpApiEndpoint.post("create", "/events", {
    payload: Public.pipe(Schema.encodeKeys(keys)),
    headers: Schema.Struct({ token: Schema.String }).pipe(Schema.encodeKeys({ token: "x-auth" }))
  }),
  HttpApiEndpoint.post("plan", "/events/plan", {
    payload: Schema.TaggedStruct("Plan", { ...Public.fields, date: Schema.String }),
    query: Schema.Struct({ page: Schema.String }).pipe(Schema.encodeKeys({ page: "p" }))
  }),
  HttpApiEndpoint.post("update", "/events/update", {
    payload: Event.mapFields(Struct.pick(["title"])).pipe(Schema.fieldsAssign({ note: Schema.String }))
  })
]
