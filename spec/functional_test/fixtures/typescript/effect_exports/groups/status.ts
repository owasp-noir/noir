import { HttpApiEndpoint, HttpApiGroup } from "effect/http-api"
export const Status = HttpApiGroup.make("status").add(HttpApiEndpoint.get("check", "/status"))
