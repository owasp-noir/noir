// Run in a disposable copy of the pinned contracts. See notes/typescript-effect-projects.md.
// Only this reference reader executes contract modules. Noir reads their source.
import { existsSync, readFileSync } from "node:fs"
import { registerHooks } from "node:module"
import { Schema } from "effect"
import ts from "typescript"

const project = process.argv[2]
const sourceRoot = new URL("./src/", import.meta.url).href
registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL?.startsWith(sourceRoot)) {
      if (project === "worker" && specifier === "@repo/domain") {
        specifier = new URL("packages/domain/src/index.ts", sourceRoot).href
      } else if (project === "warp" && specifier === "@effect-api-example/shared") {
        specifier = new URL("packages/shared/src/index.ts", sourceRoot).href
      } else if (specifier.startsWith("./") || specifier.startsWith("../")) {
        const base = specifier.replace(/\.(js|ts)$/, "")
        specifier = existsSync(new URL(base + ".ts", context.parentURL)) ? base + ".ts" : base + "/index.ts"
      }
    }
    return next(specifier, context)
  },
  load(url, context, next) {
    if (!url.startsWith(sourceRoot) || !url.endsWith(".ts")) return next(url, context)
    const source = readFileSync(new URL(url), "utf8")
    const compilerOptions = { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.ESNext }
    return { shortCircuit: true, format: "module", source: ts.transpileModule(source, { compilerOptions }).outputText }
  }
})

async function groups() {
  switch (project) {
    case "resume":
      return Object.values((await import("./src/index.ts")).JsonResumeApi.groups)
    case "motel":
      return Object.values((await import("./src/httpApi.ts")).MotelHttpApi.groups)
    case "worker":
      return Object.values((await import("./src/packages/contracts/src/api/api.ts")).WorkerApi.groups)
    case "warp":
      return Object.values((await import("./src/packages/api/src/definition/WarpApi.ts")).WarpApi.groups)
    case "warehouse":
      const { ProductApi } = await import("./src/ProductApi.ts")
      const { UserApi } = await import("./src/User.ts")
      return [...Object.values(ProductApi.groups), UserApi]
    default:
      throw new Error("Expected resume, motel, warehouse, warp or worker")
  }
}

const expected = { routes: new Set(), fields: new Set() }
const actual = { routes: new Set(), fields: new Set() }
const v3 = project === "warehouse" || project === "warp"

for (const group of await groups()) {
  for (const endpoint of Object.values(group.endpoints)) {
    const route = [endpoint.method, endpoint.path]
    expected.routes.add(JSON.stringify(route))
    const add = (key, location) => expected.fields.add(JSON.stringify([...route, key, location]))
    function read(schema, location) {
      if (!schema || schema.ast._tag === "Unknown") return
      const encoded = v3 ? Schema.encodedSchema(schema) : Schema.toEncoded(schema)
      // Fail on unfamiliar encodings instead of scoring them as empty.
      for (const field of encoded.ast.propertySignatures) add(field.name, location)
    }
    for (const [, name] of endpoint.path.matchAll(/:([a-zA-Z_0-9]+)/g)) add(name, "path")
    if (v3) {
      read(endpoint.payloadSchema.value, "json")
      read(endpoint.urlParamsSchema.value, "query")
      read(endpoint.headersSchema.value, "header")
    } else {
      read(endpoint.query, "query")
      read(endpoint.headers, "header")
      for (const [type, payload] of endpoint.payload) {
        for (const schema of payload.schemas) read(schema, type === "application/json" ? "json" : "form")
      }
    }
  }
}

for (const { method, url, params } of JSON.parse(readFileSync(0, "utf8")).endpoints) {
  actual.routes.add(JSON.stringify([method, url]))
  for (const { name, param_type } of params) actual.fields.add(JSON.stringify([method, url, name, param_type]))
}
for (const key of ["routes", "fields"]) {
  const tp = expected[key].intersection(actual[key]).size
  const fp = actual[key].size - tp
  const fn = expected[key].size - tp
  console.log(JSON.stringify({ project, key, tp, fp, fn }))
  if (fp || fn) process.exitCode = 1
}
