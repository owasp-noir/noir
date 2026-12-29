import { Schema } from "effect"
export const page = (key: typeof Schema.String) => Schema.Struct({ cursor: key })
