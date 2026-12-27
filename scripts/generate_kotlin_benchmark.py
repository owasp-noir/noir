#!/usr/bin/env python3
"""Generate a Ktor project for paired CLI performance measurements.

No Kotlin dependencies are installed or executed. Both binaries should report
GET /health and POST /body, with --fields JSON parameters on the latter.
Each optional GET handler adds one query, one header and one cookie.
Each resource adds a typed GET with a page query, four routes per file.
"""

import argparse
from pathlib import Path
from textwrap import indent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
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
    destination = args.destination
    if destination.exists() and (not destination.is_dir() or any(destination.iterdir())):
        parser.error("destination must be empty")
    destination.mkdir(parents=True, exist_ok=True)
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
