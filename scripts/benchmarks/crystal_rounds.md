# Crystal analyzer improvement rounds

Base: `c0932b9b6` from the latest `origin/main` at branch creation.

Each round records a distinct change or regression investigation and its passing focused checks. Full application, suite and lint verification follow the rounds.

| Round | Change | Verification |
| --- | --- | --- |
| 01 | Exclude comments from executable positions and resume on the following row. | 14 examples, 0 failures, 0 errors |
| 02 | Apply heredoc masking to point queries as well as statement enumeration. | 15 examples, 0 failures, 0 errors |
| 03 | Keep unterminated multiline literal contents out of route statements. | 16 examples, 0 failures, 0 errors |
| 04 | Hide unfinished multiline percent strings instead of exposing their body as code. | 17 examples, 0 failures, 0 errors |
| 05 | Do not terminate slash regexes at slashes inside character classes. | 18 examples, 0 failures, 0 errors |
| 06 | Add a shared extractor that returns every literal request key in source order. | 1 examples, 0 failures, 0 errors |
| 07 | Read both quote styles without deleting quote characters from keys. | 2 examples, 0 failures, 0 errors |
| 08 | Accept formatter whitespace and physical line breaks around literal keys. | 3 examples, 0 failures, 0 errors |
| 09 | Require executable accessor positions so a documented key cannot replace a real key. | 4 examples, 0 failures, 0 errors |
| 10 | Recognize fetch calls while keeping the default value out of the parameter name. | 5 examples, 0 failures, 0 errors |
| 11 | Recognize multi-value fetch_all request reads. | 6 examples, 0 failures, 0 errors |
| 12 | Support getter calls used by Lucky cookies and parameters. | 7 examples, 0 failures, 0 errors |
| 13 | Support raw-cookie getters without consuming a fallback value as a key. | 8 examples, 0 failures, 0 errors |
| 14 | Read literal symbol keys for typed framework parameter APIs. | 9 examples, 0 failures, 0 errors |
| 15 | Reject computed interpolation keys instead of reporting expression text as a parameter. | 10 examples, 0 failures, 0 errors |
| 16 | Keep accessor matches anchored to their complete receiver. | 11 examples, 0 failures, 0 errors |
| 17 | Parse escaped delimiters atomically so a quote inside a key cannot end it. | 12 examples, 0 failures, 0 errors |
| 18 | Decode escaped quote/backslash punctuation without stripping valid key characters. | 13 examples, 0 failures, 0 errors |
| 19 | Treat literal request-key presence checks as parameter evidence. | 14 examples, 0 failures, 0 errors |
| 20 | Skip regex work on lines without key literals and guard against dynamic key expressions. | 15 examples, 0 failures, 0 errors |
| 21 | Add a single lexical pass for sorted candidate offsets. | 34 examples, 0 failures, 0 errors |
| 22 | Batch executable-position checks for dense request expressions, avoiding quadratic prefix scans. | 35 examples, 0 failures, 0 errors |
| 23 | Resolve all route-looking candidate positions with one lexical pass. | 36 examples, 0 failures, 0 errors |
| 24 | Report the served quote/backslash characters rather than their source escapes. | 37 examples, 0 failures, 0 errors |
| 25 | Do not turn an unresolved path expression into a false literal route. | 38 examples, 0 failures, 0 errors |
| 26 | Parse inline block tails recursively so nested guards cannot close their route early. | 33 examples, 0 failures, 0 errors |
| 27 | Resume parsing after an inline end token instead of dropping outer block closers. | 34 examples, 0 failures, 0 errors |
| 28 | Bound malformed statement folding so it cannot swallow the rest of a source file. | 35 examples, 0 failures, 0 errors |
| 29 | Keep logical OR expressions together and preserve their first physical row. | 36 examples, 0 failures, 0 errors |
| 30 | Remove formatter trailing commas only in executable code, preserving literal key bytes. | 37 examples, 0 failures, 0 errors |
| 31 | Map parsed request accesses through the common engine without framework parsing duplication. | 20 examples, 0 failures, 0 errors |
| 32 | Use complete, receiver-bound Kemal request reads instead of only the first key. | 21 examples, 0 failures, 0 errors |
| 33 | Replace split-based Amber extraction with exact executable accessor matches. | 22 examples, 0 failures, 0 errors |
| 34 | Read all Grip keys with lexical boundaries, whitespace support and exact receiver checks. | 23 examples, 0 failures, 0 errors |
| 35 | Read all Lucky inputs while keeping route-bound path getters distinct from query reads. | 24 examples, 0 failures, 0 errors |
| 36 | Prevent inner expression strings from becoming request keys and retain multiple real reads. | 25 examples, 0 failures, 0 errors |
| 37 | Introduce a framework-neutral declaration index for controller method ownership and bodies. | 14 examples, 0 failures, 0 errors |
| 38 | Index request inputs by qualified controller and action, rejecting ambiguous suffix matches. | 26 examples, 0 failures, 0 errors |
| 39 | Resolve Amber route/resource inputs from their exact controller action bodies. | 27 examples, 0 failures, 0 errors |
| 40 | Attach default and explicitly named Grip action inputs, including websocket handlers. | 28 examples, 0 failures, 0 errors |
| 41 | Close active Kemal parameter attribution at the route block boundary. | 29 examples, 0 failures, 0 errors |
| 42 | Prevent helper methods after a Lucky route from adding false query parameters. | 30 examples, 0 failures, 0 errors |
| 43 | Collect handler request inputs and optional callees while route files are already parsed. | 31 examples, 0 failures, 0 errors |
| 44 | Replace the unconditional Marten GET result with each declared handler verb and its own inputs. | 32 examples, 0 failures, 0 errors |
| 45 | Resolve unique relative handler namespaces while keeping absolute references exact. | 33 examples, 0 failures, 0 errors |
| 46 | Scope map and handler names to the nearest framework shard; cache project keys without intermediate arrays. | 34 examples, 0 failures, 0 errors |
| 47 | Avoid arbitrary suffix resolution and false leaf endpoints for ambiguous map references. | 35 examples, 0 failures, 0 errors |
| 48 | Verify an absolute map name cannot silently bind to a nested namesake. | 36 examples, 0 failures, 0 errors |
| 49 | Read YAML dependency maps, including inline syntax, without mistaking other sections for dependencies. | 37 examples, 0 failures, 0 errors |
| 50 | Keep nested projects from inheriting an unrelated parent framework dependency. | 38 examples, 0 failures, 0 errors |
| 51 | Apply Crystal spec-directory conventions relative to the owning shard in monorepos. | 39 examples, 0 failures, 0 errors |
| 52 | Use one visiting set per traversal, restoring it between branches instead of duplicating it at every node. | 40 examples, 0 failures, 0 errors |
| 53 | Validate raw Grip paths before joining scopes so unrelated relative text cannot become an absolute route. | 41 examples, 0 failures, 0 errors |
| 54 | Move receiver literal parsing into the shared parser and preserve matching quote delimiters. | 42 examples, 0 failures, 0 errors |
| 55 | Support parenthesized Grip calls and quote-safe paths through the shared route parser. | 43 examples, 0 failures, 0 errors |
| 56 | Prevent receiver suffixes and nested objects from impersonating the HTTP handler context. | 44 examples, 0 failures, 0 errors |
| 57 | Retain TRACE, CONNECT and QUERY only when the handler explicitly dispatches those methods. | 45 examples, 0 failures, 0 errors |
| 58 | Slice resource/action positions instead of deleting every same-named namespace segment. | 46 examples, 0 failures, 0 errors |
| 59 | Preserve the final e in house/response/case while handling es plurals such as status and class. | 47 examples, 0 failures, 0 errors |
| 60 | Handle common irregular and unchanged plurals when deriving Lucky path parameter names. | 48 examples, 0 failures, 0 errors |
| 61 | Resolve quote-safe literal route constants and leave interpolated constant expressions unresolved. | 49 examples, 0 failures, 0 errors |
| 62 | Support get(PATH) and re-quote resolved constant values without corrupting embedded delimiters. | 50 examples, 0 failures, 0 errors |
| 63 | Drop constants reassigned to unresolved expressions instead of reporting their stale literal path. | 51 examples, 0 failures, 0 errors |
| 64 | Support quoted symbols with punctuation without deleting embedded colons. | 52 examples, 0 failures, 0 errors |
| 65 | Skip declaration regexes on ordinary body lines and reject method candidates without block boundaries early. | 53 examples, 0 failures, 0 errors |
| 66 | Keep batched scans for dense expressions and avoid offset/flag arrays for the common single-candidate case. | 54 examples, 0 failures, 0 errors |
| 67 | Apply the shared multiline lexer to direct callee extraction while preserving physical source rows. | 69 examples, 0 failures, 0 errors |
| 68 | Classify generic Amber params reads against route slots while preserving explicit query reads. | 55 examples, 0 failures, 0 errors |
| 69 | Remove obsolete regex tables and route extra verbs through the same quote-safe literal parser. | 56 examples, 0 failures, 0 errors |
| 70 | Bound inline and conditional inputs; share unconditional HTTP handler inputs across its routes and retain nested-guard/websocket reads. | 58 examples, 0 failures, 0 errors |
| 71 | Resolve lint findings and verify common HTTP inputs apply to every route without crossing branch inputs. | 59 examples, 0 failures, 0 errors |
| 72 | Verify PUT/PATCH/DELETE/HEAD/OPTIONS inputs remain separate and class methods do not become handlers. | 60 examples, 0 failures, 0 errors |
| 73 | Verify resource action filters, scoped paths and per-action parameter attribution together. | 61 examples, 0 failures, 0 errors |
| 74 | Add an end-to-end fixture combining real receivers, constants, router quotes, dense inputs and inert documentation. | 62 examples, 0 failures, 0 errors |
| 75 | Add independently derived controller input expectations to existing functional and callee fixtures. | 63 examples, 0 failures, 0 errors |
| 76 | Assert fixture-declared Marten POST/PUT/DELETE handlers and common HTTP inputs; keep regex/fallback branch inputs out of named routes. | 64 examples, 0 failures, 0 errors |
| 77 | Detach mutable parameter tags for handler reuse, aliases, resource expansions and copied router routes. | 65 examples, 0 failures, 0 errors |
| 78 | Add identical-workload timing/allocation benchmarks and a generous guard against quadratic candidate scans. | 66 examples, 0 failures, 0 errors |
| 79 | Verify slash regex classes cannot leak their state into a following percent string or route. | 20 examples, 0 failures, 0 errors |
| 80 | Verify byte-safe nested shard ownership, spec exclusion and Unicode request keys together. | 67 examples, 0 failures, 0 errors |

Follow-up code review fixed paired regex/tab boundaries, consecutive `end` tokens, raw-cookie expectations and repeated heredoc masking, and reduced temporary allocations. Final source validation and full benchmark samples are in [crystal_results.md](crystal_results.md).
