# Crystal analyzer validation

The 80-round ledger is [crystal_rounds.md](crystal_rounds.md). Each numbered round has a focused passing check and its own English commit. Follow-up review commits address paired regex delimiters, tabbed declarations, cached Marten name resolution, streaming allocation, consecutive `end` tokens, raw-cookie expectations and heredoc reanalysis.

## Scope and method

Baseline: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` (latest main when branching). Final analyzer source: `6f508cf347bd671d42f7f8885282c3af71a2cf44`.

Linux x86-64, AMD EPYC 9V74, cgroup quota 4 CPUs / 16 GiB, Crystal 1.22.0 (LLVM 22.1.3). Both application binaries use the same `just build` development flags, including Linux `--no-export-dynamic`. Parser binaries use identical `--release` flags. No unrelated compiler runs overlap the recorded measurements.

Accuracy uses seven repository fixtures: Kemal precision, Kemal, Amber, Grip, Lucky, Marten and HTTP. Both analyzers scan the same feature fixture tree, including the new Kemal precision fixture. Expected routes and inputs come from fixture declarations and the functional testers; HTTP unconditional reads apply to every route in the same handler. Route identity is `(method, url)` with trailing slashes normalized. Input identity adds `(name, param_type)`. This corpus measures regressions in the checked fixtures.

## Accuracy

| Detection | Baseline TP / FP / FN | Current TP / FP / FN |
| --- | ---: | ---: |
| Routes | 60 / 1 / 5 | 65 / 0 / 0 |
| Inputs | 40 / 2 / 61 | 101 / 0 / 0 |

## Performance and resource use

The Marten workload has 20,000 literal routes and one shared handler, with `--include=path,callee`. Each binary has one warmup and twenty measured fresh processes, alternating execution order. Peak RSS comes from that process, in KiB. Parser microbenchmarks use nine samples per workload (three executions, three samples each), after warmup and explicit GC. All checksums and the 20,000 endpoint count must match.

| Complete scan metric | Baseline median | Current median | Change |
| --- | ---: | ---: | ---: |
| Wall seconds | 2.4711 | 2.3781 | -3.8% |
| CPU seconds (user + system) | 2.6077 | 2.5013 | -4.1% |
| Peak RSS KiB | 139,604 | 134,948 | -3.3% |

The median paired wall-time change is -0.6%. Scan timings varied from 1.88–3.82 s on baseline and 1.99–3.15 s on current. The initial five samples had a slower current median; all five remain in the combined 20-sample result. These overlapping ranges limit the strength of the small gain in complete scan timing.

| Parser workload | Baseline ms | Current ms | Time change | Baseline bytes | Current bytes | Allocation change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| dense_literals_200 | 61.3117 | 3.2602 | -94.7% | 677,680 | 697,824 | +3.0% |
| dense_literals_400 | 270.7198 | 5.2257 | -98.1% | 1,353,424 | 1,340,176 | -1.0% |
| index_1000_routes | 36.5307 | 39.8350 | +9.0% | 8,864,384 | 8,867,584 | +0.0% |
| simple_literal | 2.5110 | 2.5675 | +2.2% | 1,760,128 | 1,440,112 | -18.2% |

The dense literal workload improves by about 19–52× while the simple literal workload allocates 18.2% fewer bytes. The simple literal and indexing timing regressions, and the dense-200 allocation increase, are included above. The full-scan endpoint payloads, including callee names and locations, are identical.

## Validation and review

- 80 numbered improvement rounds, each with a passing focused check.
- Final parser/Crystal regression selection: 139 examples, no failures or errors.
- `just check`: format and Ameba pass.
- Application build, basic Crystal scan (143 endpoints) and heredoc callee CLI check at the original source row pass.
- Complete suite: runner 48,339, components 2,621 and core 13,682 examples; total **64,642 examples, 0 failures, 0 errors, 0 pending**.
- Reviewed lexical masking, byte offsets, statement/block bounds, receiver matching, controller ownership, shard isolation, ambiguous names, handler verbs and mutable parameter tags. Review findings were fixed and covered by regression tests.

The shared single-module suite compilation exhausted the compiler allocator on this 16 GiB host before running examples. It was allowed to fail naturally; the documented `NOIR_SPEC_JOBS=1 just test-compact` path is used for complete local coverage. The compact compiler uses the LLVM 19 shared library. The application and parser benchmarks use the stock LLVM 22 toolchain. Suite compilation is serialized and its compiler heap is capped at 14 GiB; these compiler settings are not applied to benchmark subprocesses. No test groups are omitted.

Latest main `8d48eb561e03e4089454ddb1ccf8ff8e747ce6d1` was integrated after the isolated measurements and complete local suite. The Crystal sources are unchanged from the measured source commit. On the combined tree, the application build, format/lint, 139 focused examples, basic scan and heredoc callee CLI regression pass. The PR CI validates the complete combined tree with the stock compilers.

## Reproduce

Check out the baseline and analyzer-source commits listed above in separate worktrees. Use the same Crystal toolchain, dependencies and build flags in both. For accuracy, point both binaries at the feature worktree's fixtures and use its functional expectations. Copy `scripts/benchmarks/crystal_analyzer.cr` into the same relative location in the baseline worktree. Build both parser workloads through the compile gate:

```sh
scripts/compile_gate.sh crystal build --release scripts/benchmarks/crystal_analyzer.cr -o tmp/crystal_bench
./tmp/crystal_bench
```

Generate the identical application corpus once in an empty directory:

```sh
python3 scripts/benchmarks/generate_crystal_marten.py /tmp/noir-marten-20000
python3 scripts/benchmarks/measure_crystal_scan.py ./bin/noir /tmp/noir-marten-20000 --callee
```

Run the scan measurement in a fresh Python process per sample. Repeat once for warmup and twenty times for recording, alternating baseline/current order. Compare medians and keep endpoint counts identical. Raw recorded samples and aggregate accuracy are in [crystal_results.json](crystal_results.json).

Dynamic expressions, full macro expansion, inherited controller/handler behavior and arbitrary interprocedural data flow remain heuristic limits. These synthetic-workload results describe this corpus and toolchain.
