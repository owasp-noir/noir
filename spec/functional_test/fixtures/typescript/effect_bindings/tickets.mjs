import { HttpApiEndpoint } from "effect/http-api"
import { asFormUrlEncoded as form } from "effect/http-api/HttpApiSchema"
import { Schema } from "effect"
import { Struct as record, String as text, encodeKeys } from "effect/Schema"
import { omit } from "effect/Struct"

const hide = omit(["internal"])
const rename = encodeKeys({ user: "user_id" })
const Ticket = record({ user: text, internal: text }).mapFields(hide).pipe(rename)
const Filters = Schema.Struct({ user: text, internal: text }).mapFields(hide).pipe(rename)
const Form = record({ subject: text }).pipe(form())

export const endpoints = [
  HttpApiEndpoint.post("open", "/tickets", { payload: Ticket }),
  HttpApiEndpoint.post("find", "/tickets/find", { query: Filters }),
  HttpApiEndpoint.post("submit", "/tickets/submit", { payload: Form.pipe(Schema.annotate({ title: "Ticket" })) })
]
