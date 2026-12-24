#!/usr/bin/env python3
"""Generate a Ktor model-heavy project for paired CLI performance measurements.

No Kotlin dependencies are installed or executed. Both binaries should report
GET /health and POST /body, with --fields JSON parameters on the latter.
"""

import argparse
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--models", type=int, default=4000)
    parser.add_argument("--fields", type=int, default=50)
    args = parser.parse_args()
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
    fields = ",\n".join(f"    val field{i}: String" for i in range(args.fields))
    comment = "// model 데이터 " + "x" * 1024 + "\n"
    for index in range(args.models):
        (destination / f"Payload{index}.kt").write_text(
            f"package bench\n{comment}data class Payload{index}(\n{fields}\n)\n",
            encoding="utf-8",
        )
    print(f"Generated {args.models} models with {args.fields} fields in {destination}")


if __name__ == "__main__":
    main()
