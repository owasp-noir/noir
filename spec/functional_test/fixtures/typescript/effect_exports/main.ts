import { HttpApi } from "effect/http-api"
import * as Groups from "./groups"

export class Api extends HttpApi.make("api")
  .add(Groups.Items)
  .add(Groups.Status)
  .prefix("/v2") {}
