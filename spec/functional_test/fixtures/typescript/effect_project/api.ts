import { HttpApi } from "effect/http-api"
import { Accounts as Users, Status } from "./groups.js"

export class Api extends HttpApi.make("app")
  .add(Users)
  .prefix("/v1")
  .add(Status)
  .prefix("/api") {}
