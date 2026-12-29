import { Schema } from "effect"

export const Edit = Schema.Struct({
  email: Schema.String,
  active: Schema.Boolean
})
