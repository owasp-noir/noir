import { HttpApiEndpoint } from "@effect/platform"
import { param as path } from "@effect/platform/HttpApiSchema"
import { Struct as record, String as text, fromKey, optional, omit } from "effect/Schema"

const key = fromKey("contact_id")
const Contact = record({ id: optional(text).pipe(key), email: text, privateNote: text })
const visible = omit("privateNote")
const Headers = record({ tenant: fromKey(optional(text), "x-tenant") })

export const endpoints = [
  HttpApiEndpoint.post("create", "/contacts").setPayload(Contact.omit("privateNote")).setHeaders(Headers),
  HttpApiEndpoint.get("byId")`/contacts/${path("id", text)}`,
  HttpApiEndpoint.get("search")`/search/${text}`.setUrlParams(
    record({ email: text, privateNote: text }).pipe(visible)
  )
]
