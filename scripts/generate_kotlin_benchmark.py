#!/usr/bin/env python3
"""Generate a Ktor, http4k or Spring project for paired CLI performance measurements.

No Kotlin dependencies are installed or executed. For Ktor, expect
GET /health and POST /body, with --fields JSON parameters on the latter.
Each optional GET handler adds one query, one header and one cookie.
Each resource adds a typed GET with a page query, four routes per file.
With --http4k, expect GET /health plus GET /items/{index} with a query
and a header. The models import Request but contain no routes.
With --spring, generate only the requested controllers. Every controller route reads
a page query and an X-Org header. The paths variant maps eight URLs per method.
The inline and reference scenarios exercise route discovery with no inputs.
"""

import argparse
from pathlib import Path
from textwrap import indent


def generate_http4k(destination, models, fields, handlers):
    imports = "package bench\nimport org.http4k.core.*\nimport org.http4k.routing.*\n"
    (destination / "Routes.kt").write_text(
        imports + 'val health = routes("/health" bind Method.GET to { Response(Status.OK) })\n',
        encoding="utf-8",
    )
    for start in range(0, handlers, 20):
        routes = ",\n".join(
            f'    "/items/{i}" bind Method.GET to {{ req: Request ->\n'
            '        val page = req.query("page")\n'
            '        val auth = req.header("Authorization")\n'
            '        Response(Status.OK)\n    }'
            for i in range(start, min(start + 20, handlers))
        )
        (destination / f"Items{start}.kt").write_text(
            imports + f"val items{start} = routes(\n{routes}\n)\n", encoding="utf-8",
        )
    properties = ",\n".join(f"    val field{i}: String" for i in range(fields))
    for index in range(models):
        (destination / f"Payload{index}.kt").write_text(
            "package bench\nimport org.http4k.core.Request\n"
            f"data class Payload{index}(val request: Request,\n{properties}\n)\n",
            encoding="utf-8",
        )


def generate_webflux(destination, mode, handlers):
    imports = ("package bench\nimport org.springframework.context.annotation.*\n"
               "import org.springframework.web.reactive.function.server.*\n")
    for start in range(0, handlers, 25):
        lines = [imports, f"@Configuration\nclass Items{start} {{",
                 "    @Bean", "    fun routes(h: Handler) = coRouter {"]
        for i in range(start, min(start + 25, handlers)):
            if mode == "inline":
                lines.append(f'        GET("/items/{i}") {{ ServerResponse.ok().buildAndAwait() }}')
            else:
                lines.append(f'        GET("/items/{i}", h::show)')
        lines += ["    }", "}", ""]
        (destination / f"Items{start}.kt").write_text("\n".join(lines), encoding="utf-8")


def generate_spring(destination, mode, handlers):
    imports = ("package bench\nimport org.springframework.web.bind.annotation.*\n"
               "import jakarta.servlet.http.HttpServletRequest\n")
    for start in range(0, handlers, 20):
        methods = []
        for i in range(start, min(start + 20, handlers)):
            paths = f'"/items/{i}"'
            if mode == "paths":
                paths = "value = [" + ", ".join(f'"/v{v}/items/{i}"' for v in range(8)) + "]"
            if mode == "servlet":
                signature = f'req{i}: HttpServletRequest'
                body = f'req{i}.getParameter("page") to req{i}.getHeader("X-Org")'
            else:
                signature = '@RequestParam("page") page: Int, @RequestHeader("X-Org") org: String'
                body = 'page to org'
            methods.append(f'    @GetMapping({paths})\n    fun list{i}({signature}) = {body}\n')
        (destination / f"Items{start}.kt").write_text(
            imports + f"@RestController\nclass Items{start} {{\n" + "".join(methods) + "}\n",
            encoding="utf-8",
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    framework = parser.add_mutually_exclusive_group()
    framework.add_argument("--http4k", action="store_true")
    framework.add_argument("--spring", choices=["annotated", "servlet", "paths", "inline", "reference"])
    parser.add_argument("--models", type=int, default=4000)
    parser.add_argument("--fields", type=int, default=50)
    parser.add_argument("--handlers", type=int, default=0)
    parser.add_argument("--resources", type=int, default=0)
    parser.add_argument("--local-functions", action="store_true",
                        help="read each item handler's inputs through a local suspend function")
    args = parser.parse_args()
    if args.resources < 0:
        parser.error("resource count cannot be negative")
    if args.handlers < 0:
        parser.error("handler count cannot be negative")
    if args.models < 1 or args.fields < 1:
        parser.error("model and field counts must be positive")
    if args.spring and not args.handlers:
        parser.error("--spring requires a positive --handlers count")
    if (args.http4k or args.spring) and (args.local_functions or args.resources):
        parser.error("resources and local functions require Ktor")
    destination = args.destination
    if destination.exists() and (not destination.is_dir() or any(destination.iterdir())):
        parser.error("destination must be empty")
    destination.mkdir(parents=True, exist_ok=True)
    if args.spring in ("inline", "reference"):
        generate_webflux(destination, args.spring, args.handlers)
        return
    if args.spring:
        generate_spring(destination, args.spring, args.handlers)
        return
    if args.http4k:
        generate_http4k(destination, args.models, args.fields, args.handlers)
        return
    (destination / "build.gradle.kts").write_text(
        'dependencies { implementation("io.ktor:ktor-server-core:3.1.2") }\n',
        encoding="utf-8",
    )
    (destination / "Routes.kt").write_text(
        'package bench\nimport io.ktor.server.routing.*\n'
        'import io.ktor.server.request.receive\n'
        'fun Route.api() {\n'
        '    get("/health") {}\n'
        '    post("/body") { val input = call.receive<Payload0>() }\n'
        '}\n',
        encoding="utf-8",
    )
    for start in range(0, args.handlers, 20):
        routes = []
        for index in range(start, min(start + 20, args.handlers)):
            body = (
                '        val params = call.request.queryParameters\n'
                '        val page = params.get("page")\n'
                '        val auth = call.request.header("Authorization")\n'
                '        val session = call.request.cookies["session"]\n'
                '        call.respond(listOf(page, auth, session))\n'
            )
            if args.local_functions:
                body = ('        suspend fun inputs() {\n' + indent(body, '    ')
                        + '        }\n        inputs()\n')
            routes.append(f'    get("/items/{index}") {{\n' + body + '    }\n')
        (destination / f"Items{start}.kt").write_text(
            "package bench\nimport io.ktor.server.routing.*\n"
            "import io.ktor.server.request.*\nimport io.ktor.server.response.*\n"
            f"fun Route.items{start}() {{\n" + "".join(routes) + "}\n",
            encoding="utf-8",
        )

    for start in range(0, args.resources, 50):
        definitions = "".join(
            f'@Resource("/resource/{i}") class Item{i}(val page: Int)\n'
            for i in range(start, min(start + 50, args.resources))
        )
        (destination / f"Resources{start}.kt").write_text(
            "package model\nimport io.ktor.resources.Resource\n" + definitions,
            encoding="utf-8",
        )
    for start in range(0, args.resources, 4):
        routes = "".join(
            f"    get<Item{i}> {{}}\n"
            for i in range(start, min(start + 4, args.resources))
        )
        (destination / f"Typed{start}.kt").write_text(
            "package bench\nimport io.ktor.server.routing.*\n"
            "import io.ktor.server.resources.*\nimport model.*\n"
            f"fun Route.typed{start}() {{\n" + routes + "}\n",
            encoding="utf-8",
        )

    fields = ",\n".join(f"    val field{i}: String" for i in range(args.fields))
    comment = "// model 데이터 " + "x" * 1024 + "\n"
    for index in range(args.models):
        (destination / f"Payload{index}.kt").write_text(
            f"package bench\n{comment}data class Payload{index}(\n{fields}\n)\n",
            encoding="utf-8",
        )
    print(f"Generated {args.models} models and {args.handlers} item handlers and {args.resources} resources in {destination}")


if __name__ == "__main__":
    main()
