"""Measure one Noir scan in an isolated process (peak RSS is normalized to KiB)."""

import argparse
import json
import resource
import subprocess
import sys
import time
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("corpus", type=Path)
    parser.add_argument("--callee", action="store_true")
    args = parser.parse_args()
    command = [str(args.binary.resolve()), "scan", str(args.corpus), "-f", "json", "--no-log"]
    if args.callee:
        command.append("--include=path,callee")
    start = time.perf_counter()
    result = subprocess.run(command, capture_output=True, text=True, check=True)
    elapsed = time.perf_counter() - start
    report = json.loads(result.stdout)
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    print(json.dumps({
        "seconds": elapsed,
        "max_rss_kib": usage.ru_maxrss // 1024 if sys.platform == "darwin" else usage.ru_maxrss,
        "user_seconds": usage.ru_utime,
        "system_seconds": usage.ru_stime,
        "endpoints": len(report["endpoints"]),
        "params": sum(len(endpoint.get("params", [])) for endpoint in report["endpoints"]),
    }))


if __name__ == "__main__":
    main()
