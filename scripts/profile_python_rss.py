"""Sample Linux RSS by mapping during strict scans of one source directory."""

import argparse
import json
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time

MAPPING = re.compile(r"^[0-9a-f]+-[0-9a-f]+ (\S+) \S+ \S+ \d+\s*(.*)$")


def components(smaps, binary):
    values = dict(total=0, anonymous=0, code=0, data=0, other=0)
    group = "other"
    for line in smaps.splitlines():
        if line.startswith("Rss:"):
            size = int(line.split()[1])
            values["total"] += size
            values[group] += size
        elif line.startswith("Anonymous:"):
            # Private dirty pages in a file mapping can be anonymous.
            size = int(line.split()[1])
            values["anonymous"] += size
            values[group] -= size
        elif match := MAPPING.match(line):
            permissions, path = match.groups()
            group = "other"
            if path == binary:
                group = "code" if "x" in permissions else "data"
    return values


def measure(binary, directory):
    with tempfile.TemporaryFile() as output:
        command = [binary, "scan", directory, "--strict", "--no-log", "-f", "json"]
        peak = None
        with subprocess.Popen(command, stdout=output) as process:
            smaps = Path(f"/proc/{process.pid}/smaps")
            while process.poll() is None:
                try:
                    snapshot = smaps.read_text(errors="replace")
                except (FileNotFoundError, ProcessLookupError):
                    break
                sample = components(snapshot, str(binary))
                if peak is None or sample["total"] > peak["total"]:
                    peak = sample
                time.sleep(0.004)
            if process.wait():
                raise subprocess.CalledProcessError(process.returncode, command)
        output.seek(0)
        report = json.load(output)
        if report.get("errors") or not report["endpoints"] or not peak or not peak["code"]:
            raise ValueError(f"Missing scan or executable mapping for {binary}")
        return peak


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("binaries", nargs="+", type=Path)
    parser.add_argument("--runs", type=int, default=12)
    args = parser.parse_args()
    if args.runs < 1 or not Path("/proc/self/smaps").exists():
        parser.error("Require Linux smaps and a positive run count")
    samples = {b.resolve(): [] for b in args.binaries}
    for run in range(args.runs):
        for binary in (reversed(samples) if run % 2 else samples):
            samples[binary].append(measure(binary, args.directory))
    for binary, rows in samples.items():
        medians = {k: statistics.median(r[k] for r in rows) for k in rows[0]}
        print(json.dumps(dict(binary=str(binary), median_kib=medians, samples=rows)))


if __name__ == "__main__":
    main()
