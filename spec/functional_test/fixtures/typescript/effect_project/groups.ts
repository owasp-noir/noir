import { HttpApiEndpoint, HttpApiGroup } from "effect/http-api"
import { Edit as Input } from "./schemas"

export class Accounts extends HttpApiGroup.make("accounts")
  .add(
    HttpApiEndpoint.get("list", "/"),
    HttpApiEndpoint.put("update", "/:id", { payload: Input })
  )
  .prefix("/accounts") {}

export const Status = HttpApiGroup.make("status")
  .add(HttpApiEndpoint.get("check", "/status"))
