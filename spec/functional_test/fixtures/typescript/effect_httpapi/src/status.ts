import { HttpApiEndpoint, HttpApiGroup } from "@effect/platform"

const base = "/internal"
export const Status = HttpApiGroup.make("status")
  .add(HttpApiEndpoint.get("ready", `${base}/ready`))
  .add(HttpApiEndpoint.head("live", "/live"))
  .prefix("/ops")
