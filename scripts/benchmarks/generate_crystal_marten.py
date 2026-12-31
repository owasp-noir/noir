"""Generate a deterministic Marten corpus for analyzer timing comparisons."""

import argparse
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--routes", type=int, default=20000)
    args = parser.parse_args()
    if args.routes < 1:
        parser.error("--routes must be positive")
    if args.output.exists() and (not args.output.is_dir() or any(args.output.iterdir())):
        parser.error("output must be an empty directory")
    source = args.output / "src"
    source.mkdir(parents=True, exist_ok=True)
    (args.output / "shard.yml").write_text(
        "name: benchmark\nversion: 0.1.0\ndependencies:\n"
        "  marten:\n    github: martenframework/marten\n"
    )
    (source / "routes.cr").write_text(
        'require "marten"\nMarten.routes.draw do\n'
        + "".join(f'  path "/route{i:05d}", Users\n' for i in range(1, args.routes + 1))
        + "end\n"
    )
    (source / "users.cr").write_text(
        'class Users < Marten::Handler\n  def get\n    respond "ok"\n  end\nend\n'
    )
    print(f"Generated {args.routes} routes in {args.output}")


if __name__ == "__main__":
    main()
