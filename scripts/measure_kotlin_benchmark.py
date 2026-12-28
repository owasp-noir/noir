"""Compare identical CLI builds on Linux using generated Kotlin workloads.

Run from the repository root after creating these projects:
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-models --models 2000
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-handlers --models 1 --handlers 2000
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-locals --models 1 --handlers 2000 --local-functions
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-resources --models 1 --resources 800
    python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --pairs 21
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-http4k-models --http4k --models 500
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-http4k-handlers --http4k --models 1 --handlers 500
    python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --scenarios http4k-models http4k-handlers

    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-spring-annotated --spring annotated --handlers 1000
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-spring-servlet --spring servlet --handlers 1000
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-spring-paths --spring paths --handlers 250
    python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --scenarios spring-annotated spring-servlet spring-paths

    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-spring-inline --spring inline --handlers 1000
    python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-spring-reference --spring reference --handlers 1000
    python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --scenarios spring-inline spring-reference

Every scan must produce exactly the expected endpoints and input locations.
A fresh worker measures each CLI child's CPU time and peak RSS independently.
Warm up both binaries, alternate their order, and retain every sample.
"""
import argparse
import json
from pathlib import Path
import resource
import statistics
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / 'tmp/kotlin-benchmark-config.yml'
SCENARIOS = {'models': (2000, 0, 0), 'handlers': (1, 2000, 0),
             'locals': (1, 2000, 0), 'resources': (1, 0, 800)}
SPRING = {'spring-annotated': 1000, 'spring-servlet': 1000, 'spring-paths': 250,
          'spring-inline': 1000, 'spring-reference': 1000}
HTTP4K = {'http4k-models': (500, 0, 0), 'http4k-handlers': (1, 500, 0)}


def expected_routes(scenario):
    if scenario in ('spring-inline', 'spring-reference'):
        return {('GET', f'/items/{i}'): set() for i in range(SPRING[scenario])}
    if scenario in SPRING:
        prefixes = [f'/v{i}' for i in range(8)] if scenario == 'spring-paths' else ['']
        return {('GET', f'{prefix}/items/{i}'): {('page', 'query'), ('X-Org', 'header')}
                for i in range(SPRING[scenario]) for prefix in prefixes}
    if scenario in HTTP4K:
        rows = {('GET', '/health'): set()}
        for i in range(HTTP4K[scenario][1]):
            rows[('GET', f'/items/{i}')] = {('page', 'query'), ('Authorization', 'header')}
        return rows
    _, handlers, resources = SCENARIOS[scenario]
    rows = {('GET', '/health'): set(), ('POST', '/body'): {(f'field{i}', 'json') for i in range(50)}}
    for i in range(handlers):
        rows[('GET', f'/items/{i}')] = {('page', 'query'), ('Authorization', 'header'), ('session', 'cookie')}
    for i in range(resources):
        rows[('GET', f'/resource/{i}')] = {('page', 'query')}
    return rows


def worker(binary, scenario):
    tech = "kotlin_http4k" if scenario in HTTP4K else "kotlin_ktor"
    if scenario in SPRING:
        tech = "kotlin_spring"
    command = [str(Path(binary).resolve()), 'scan', str(ROOT / f'tmp/kotlin-{scenario}'),
               '--config-file', str(CONFIG), '--concurrency', '1', '--no-color', '--no-spinner',
               '--no-log', '--techs', tech, '--only-techs', tech, '-f', 'json']
    started = time.perf_counter_ns()
    result = subprocess.run(command, cwd=ROOT, capture_output=True, check=True, timeout=120)
    wall = (time.perf_counter_ns() - started) / 1e6
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    report = json.loads(result.stdout)
    if report['errors']:
        raise ValueError(f"scan errors: {report['errors']}")
    rows = {}
    for endpoint in report['endpoints']:
        key = endpoint['method'], endpoint['url']
        if key in rows:
            raise ValueError(f'duplicate endpoint: {key}')
        parameters = endpoint.get('params', [])
        rows[key] = {(p['name'], p.get('param_type', p.get('type'))) for p in parameters}
        if len(rows[key]) != len(parameters):
            raise ValueError(f'duplicate input location: {key}')
    wanted = expected_routes(scenario)
    if rows.keys() != wanted.keys():
        raise ValueError({'extra': sorted(rows.keys() - wanted.keys())[:10],
                          'missing': sorted(wanted.keys() - rows.keys())[:10]})
    if rows != wanted:
        raise ValueError([(key, rows[key], wanted[key]) for key in rows if rows[key] != wanted[key]][:5])
    return {'wall_ms': wall, 'cpu_ms': (usage.ru_utime + usage.ru_stime) * 1000, 'peak_kib': usage.ru_maxrss, 'routes': len(rows), 'params': sum(map(len, rows.values()))}


def measure(binary, scenario):
    result = subprocess.run([sys.executable, __file__, '--worker', binary, scenario], capture_output=True, text=True, timeout=150)
    if result.returncode:
        raise RuntimeError(f'{scenario} scan failed for {binary}: {result.stderr}')
    return json.loads(result.stdout)


def main():
    if sys.platform != 'linux':
        raise SystemExit('Run this benchmark on Linux, where peak RSS is reported in KiB.')
    if len(sys.argv) > 1 and sys.argv[1] == '--worker':
        print(json.dumps(worker(sys.argv[2], sys.argv[3])))
        return
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('baseline')
    parser.add_argument('candidate')
    parser.add_argument('--pairs', type=int, default=9)
    parser.add_argument('--scenarios', nargs='+', choices=[*SCENARIOS, *HTTP4K, *SPRING], default=list(SCENARIOS))
    parser.add_argument('--output', type=Path, default=ROOT / 'tmp/kotlin-paired-results.json')
    args = parser.parse_args()
    if args.pairs < 1:
        parser.error('pairs must be positive')
    CONFIG.write_text('{}\n')
    binaries = {'baseline': args.baseline, 'candidate': args.candidate}
    reports = {}
    for scenario in args.scenarios:
        samples = {name: [] for name in binaries}
        for binary in binaries.values():
            measure(binary, scenario)
        for i in range(args.pairs):
            names = list(binaries) if i % 2 == 0 else list(reversed(binaries))
            for name in names:
                samples[name].append(measure(binaries[name], scenario))
        summary = {name: {metric: statistics.median(row[metric] for row in rows) for metric in rows[0]} for name, rows in samples.items()}
        reports[scenario] = {'samples': samples, 'median': summary}
        print(scenario, json.dumps(summary), flush=True)
        args.output.write_text(json.dumps(reports, indent=2) + '\n')


if __name__ == '__main__':
    main()
