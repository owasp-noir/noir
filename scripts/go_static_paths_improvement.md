# Go static path improvement rounds

Base: main `c0932b9b6e3e55d3e08ece9abee50c5b56829230`.

Each round is a separately asserted behavior. Related rounds share parser fixes.
The preserved main checkout is used to replay the same regression cases.
These controlled cases do not estimate precision or recall on arbitrary projects.
| Rounds | Behavior | Main | Updated |
|---|---|---|---|
| 01–10 | Import aliases, package shadows, blank and dot imports | 4/10 pass | 10/10 pass |
| 11–30 | Unicode trimming, bounded repetition and replacement, slice joins | 5/20 pass | 20/20 pass |
| 31–45 | Path components, URL escaping, scalar conversions | 1/15 pass | 15/15 pass |
| 46–65 | Go format fragments, scalar spacing, padding, precision and quoting | 2/20 pass | 20/20 pass |
| 66–75 | Expansion budgets and Go byte-slice bounds | 6/10 pass | 10/10 pass |
| 76–80 | Grouped shadows, forward dependencies and allocation scaling | 2/5 pass | 5/5 pass |

All 80 rounds pass. Preserved main passes 20 rounds.

The first group fixes four false static values and two missed static values.

## Review follow-up

Rounds 81–93 cover issues found during review: Go zero padding with precision,
zero-value integer precision, alternate base prefixes, general integer flags,
octal O, unsupported raw quoting, non-path dynamic messages, local type aliases,
unrelated dot imports, escaped import paths and bounded wrapper/argument growth.
All 93 focused examples pass. Package initializers keep their existing fast path by indexing function locals only when a helper is used inside a function.

A differential check generated 4,198 Go reference expressions using Go 1.27.5.
The analyzer folded 3,811 of them; every returned value matched Go. Unsupported
representations remain unread. These combinations are validation inputs, not
additional improvement rounds. The first broad Go parser run found a non-path
message regression, which the review fixed without changing its expectation.

