# TypeScript analyzer improvement rounds

Base: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` (main).

Each numbered round has a separate commit and focused regression validation.
The validation report distinguishes focused checks, CLI snapshots, full-suite
attempts, and performance measurements. Final-head full CI is required before merge.

| Round | Change | Validation |
| --- | --- | --- |
| 01 | normalize DTO grammar extensions | Uppercase TS/MTS/CTS casts retain DTO fields; 1 examples, 0 failures, 0 errors, 0 pending. |
| 02 | exclude static controller methods | Static methods are absent from controller prototypes; 1 examples, 0 failures, 0 errors, 0 pending. |
| 03 | exclude decorated accessors from routes | Getter and setter descriptors cannot be called as handlers; 2 examples, 0 failures, 0 errors, 0 pending. |
| 04 | ignore controller constructor routes | Constructors are excluded from prototype handler discovery; 3 examples, 0 failures, 0 errors, 0 pending. |
| 05 | exclude runtime private controller methods | Private slots are distinct from erased TypeScript accessibility; 4 examples, 0 failures, 0 errors, 0 pending. |
| 06 | unwrap parenthesized decorator expressions | Parenthesized class and route decorator calls resolve; 5 examples, 0 failures, 0 errors, 0 pending. |
| 07 | decode literal controller method names | Quoted and computed string handler names retain their runtime keys; 6 examples, 0 failures, 0 errors, 0 pending. |
| 08 | read computed literal DTO fields | Literal and asserted property keys resolve before neighboring fields; 2 examples, 0 failures, 0 errors, 0 pending. |
| 09 | normalize numeric DTO property keys | Computed, hexadecimal, separated, and exponential numeric keys; 3 examples, 0 failures, 0 errors, 0 pending. |
| 10 | resolve immutable DTO field keys | Forward constant aliases resolve and cyclic keys terminate; 4 examples, 0 failures, 0 errors, 0 pending. |
| 11 | require immutable DTO schema bindings | Reassigned schemas stay unresolved and const trivia is accepted; 5 examples, 0 failures, 0 errors, 0 pending. |
| 12 | unwrap parenthesized DTO types | Named and inline parenthesized annotations preserve fields; 6 examples, 0 failures, 0 errors, 0 pending. |
| 13 | resolve DTO intersection shapes | Every intersection operand must resolve; ambiguous unions stay opaque; 7 examples, 0 failures, 0 errors, 0 pending. |
| 14 | expand readonly DTO array item shapes | Readonly and parenthesized item arrays preserve known object fields; 8 examples, 0 failures, 0 errors, 0 pending. |
| 15 | hoist DTO import bindings | Mapped-type aliases resolve regardless of import declaration order; 9 examples, 0 failures, 0 errors, 0 pending. |
| 16 | expand generic DTO array types | Array wrappers honor local type shadowing in inline annotations; 10 examples, 0 failures, 0 errors, 0 pending. |
| 17 | expand readonly DTO utility types | Readonly changes mutability without hiding request data; 11 examples, 0 failures, 0 errors, 0 pending. |
| 18 | select DTO fields with Pick | Literal unions select known keys and dynamic masks stay opaque; 12 examples, 0 failures, 0 errors, 0 pending. |
| 19 | omit selected DTO utility fields | Composed key projections preserve the original DTO shape; 13 examples, 0 failures, 0 errors, 0 pending. |
| 20 | expand finite Record DTO keys | Literal Record keys expand while open dictionaries remain unresolved; 14 examples, 0 failures, 0 errors, 0 pending. |
| 21 | preserve Partial DTO field presence | Partial retains known fields and marks direct members optional; 15 examples, 0 failures, 0 errors, 0 pending. |
| 22 | preserve Required DTO field presence | Required wins over nested Partial and optional signatures; 16 examples, 0 failures, 0 errors, 0 pending. |
| 23 | merge reopened DTO interfaces | Interface augmentation retains fields from every declaration; 17 examples, 0 failures, 0 errors, 0 pending. |
| 24 | retain constructor DTO property schemas | Public parameter properties carry types and optional presence; 18 examples, 0 failures, 0 errors, 0 pending. |
| 25 | exclude callable DTO property variants | Optional callbacks, call signatures, and asserted functions are behavior; 19 examples, 0 failures, 0 errors, 0 pending. |
| 26 | bind mapped DTO helpers to imports | Namespace helpers resolve and foreign lookalikes remain opaque; 20 examples, 0 failures, 0 errors, 0 pending. |
| 27 | index DTO enum keys before shapes | Later enum declarations can supply computed member names; 21 examples, 0 failures, 0 errors, 0 pending. |
| 28 | retain implicit numeric DTO enums | Numeric enum sequences reset explicitly and unknown values stay opaque; 22 examples, 0 failures, 0 errors, 0 pending. |
| 29 | resolve DTO enum member references | Enum aliases retain distinct field keys and unique schema values; 23 examples, 0 failures, 0 errors, 0 pending. |
| 30 | retain numeric and mixed DTO enum schemas | Numeric literal forms, fractional increments, and mixed enum types; 24 examples, 0 failures, 0 errors, 0 pending. |
| 31 | resolve scalar DTO type aliases | Aliased scalar and array schemas resolve with bounded recursion; 25 examples, 0 failures, 0 errors, 0 pending. |
| 32 | parse complex DTO array schemas with AST | Readonly, parenthesized, and spaced array annotations retain items; 26 examples, 0 failures, 0 errors, 0 pending. |
| 33 | retain literal DTO scalar schemas | String, numeric, boolean, and aliased literal constraints; 27 examples, 0 failures, 0 errors, 0 pending. |
| 34 | retain nullable DTO union schemas | Finite unions, widened alternatives, and unknown members stay distinct; 28 examples, 0 failures, 0 errors, 0 pending. |
| 35 | preserve DTO array union item schemas | Array precedence and item nullability remain independent; 29 examples, 0 failures, 0 errors, 0 pending. |
| 36 | retain DTO tuple item schemas | Readonly tuple labels, optional slots, and rest items describe arrays; 30 examples, 0 failures, 0 errors, 0 pending. |
| 37 | retain inherited DTO field metadata | Inherited enums, optional fields, projections, and overrides retain origin; 31 examples, 0 failures, 0 errors, 0 pending. |
| 38 | memoize inherited DTO metadata expansion | Eighteen inheritance diamonds keep allocations below 3 MiB; 32 examples, 0 failures, 0 errors, 0 pending. |
| 39 | retain inline DTO annotation metadata | Inline objects and composed utility annotations keep field schemas; 33 examples, 0 failures, 0 errors, 0 pending. |
| 40 | retain mapped DTO field presence | Nest PartialType and RequiredType override inherited presence; 34 examples, 0 failures, 0 errors, 0 pending. |
| 41 | bind DTO validators through imports | Validation aliases and namespaces resolve without foreign decorator guesses; 35 examples, 0 failures, 0 errors, 0 pending. |
| 42 | normalize namespaced DTO type references | Comments and whitespace between namespace segments do not hide types; 36 examples, 0 failures, 0 errors, 0 pending. |
| 43 | validate DTO metadata wrapper provenance | Opaque wrappers cannot inherit input metadata from discarded arguments; 37 examples, 0 failures, 0 errors, 0 pending. |
| 44 | scope inline DTO field keys to their module | Inline annotations resolve local constant and enum property keys; 38 examples, 0 failures, 0 errors, 0 pending. |
| 45 | cache repeated DTO field expansion | Repeated deep DTO lookups allocate under 2 MiB with isolated results; 39 examples, 0 failures, 0 errors, 0 pending. |
| 46 | reuse parsed inline DTO annotations | Known and opaque inline annotations share bounded parse caches; 40 examples, 0 failures, 0 errors, 0 pending. |
| 47 | isolate returned DTO schema metadata | Mutating returned enum and item arrays cannot change later lookups; 41 examples, 0 failures, 0 errors, 0 pending. |
| 48 | cache complete DTO member schemas | Complex schemas reuse parsing while recursive cutoffs remain local; 42 examples, 0 failures, 0 errors, 0 pending. |
| 49 | reuse resolved DTO metadata origins | Deep metadata inheritance resolves once per annotation and module; 43 examples, 0 failures, 0 errors, 0 pending. |
| 50 | coalesce concurrent DTO module reads | Concurrent workers read each module once, including unreadable sources; 44 examples, 0 failures, 0 errors, 0 pending. |
| 51 | resolve named raw DTO schema shapes | Forward const shape aliases resolve while mutable bindings stay opaque; 45 examples, 0 failures, 0 errors, 0 pending. |
| 52 | expand bounded DTO object shape spreads | Repeated spread fanout is memoized and cyclic shapes stay opaque; 46 examples, 0 failures, 0 errors, 0 pending. |
| 53 | resolve proven DTO schema shape projections | Projected field maps compose while schema instances and decoy shapes stay opaque; 47 examples, 0 failures, 0 errors, 0 pending. |
| 54 | collect wide DTO schema fields in one pass | A 1200-field DTO shape allocates under 2 MiB in source order; 48 examples, 0 failures, 0 errors, 0 pending. |
| 55 | compose DTO schema extensions | Extend and safeExtend accept named and projected field maps; 49 examples, 0 failures, 0 errors, 0 pending. |
| 56 | combine DTO schema merge operands | Merge, intersection, and alternative chains contribute unique input keys; 50 examples, 0 failures, 0 errors, 0 pending. |
| 57 | resolve DTO schema union constructors | Named tuples and intersection constructors contribute object variants; 51 examples, 0 failures, 0 errors, 0 pending. |
| 58 | honor DTO schema selection mask values | Boolean masks, shorthand flags, and spread overrides select exact keys; 52 examples, 0 failures, 0 errors, 0 pending. |
| 59 | bind DTO schema constructors to Zod imports | Aliased and CommonJS Zod namespaces resolve without local lookalikes; 53 examples, 0 failures, 0 errors, 0 pending. |
| 60 | preserve DTO fields through Zod combinators | Input-preserving metadata, presence, and validation combinators retain keys; 54 examples, 0 failures, 0 errors, 0 pending. |
| 61 | prove concise DTO schema wrapper arrows | Single-parameter arrows preserve schema and raw-shape wrapper inputs; 55 examples, 0 failures, 0 errors, 0 pending. |
| 62 | unwrap DTO wrapper and factory results | Assertions and parentheses preserve wrapper results and returned classes; 56 examples, 0 failures, 0 errors, 0 pending. |
| 63 | reject reassigned DTO wrapper parameters | Initializer assignments cannot prove transparent schema wrappers; 57 examples, 0 failures, 0 errors, 0 pending. |
| 64 | reject asynchronous DTO factory guesses | Promises are not immediate schema values or constructable DTO classes; 58 examples, 0 failures, 0 errors, 0 pending. |
| 65 | retain DTO shapes behind nullish types | A single known object alternative survives nullish and NonNullable wrappers; 59 examples, 0 failures, 0 errors, 0 pending. |
| 66 | resolve DTO projection key type aliases | Forward finite key aliases apply to named and inline Pick/Omit utilities; 60 examples, 0 failures, 0 errors, 0 pending. |
| 67 | scope generic DTO type parameters | Generic parameters cannot borrow module types or builtin utility semantics; 61 examples, 0 failures, 0 errors, 0 pending. |
| 68 | respect local DTO value bindings | Mutable and destructured locals cannot borrow global literal or Zod identities; 62 examples, 0 failures, 0 errors, 0 pending. |
| 69 | keep generic DTO aliases opaque without substitution | Generic aliases and arrow factories cannot borrow unrelated module types; 63 examples, 0 failures, 0 errors, 0 pending. |
| 70 | reject mutable contract schema aliases | Contract input schemas follow the same immutable binding rule as paths; 1 examples, 0 failures, 0 errors, 0 pending. |
| 71 | normalize contract path parameter names | Optional, constrained, composite, and catch-all slots stay out of query inputs; 2 examples, 0 failures, 0 errors, 0 pending. |
| 72 | reuse contract path slot lookups | Repeated field batches reuse path slots and path setters invalidate the cache; 3 examples, 0 failures, 0 errors, 0 pending. |
| 73 | exclude inferred DTO callback properties | Generator values and constructor callback defaults are behavior rather than input data; 64 examples, 0 failures, 0 errors, 0 pending. |
| 74 | resolve anonymous DTO class exports | Anonymous default classes and class-valued bindings retain data fields; 65 examples, 0 failures, 0 errors, 0 pending. |
| 75 | keep merged DTO dictionaries opaque | An unresolved interface declaration cannot be replaced by a partial reopened shape; 66 examples, 0 failures, 0 errors, 0 pending. |
| 76 | cover cross-file DTO precision in NestJS | Registered project imports retain defaults, projected schemas, and metadata; 67 examples, 0 failures, 0 errors, 0 pending. |
| 77 | add reproducible analyzer microbenchmarks | Five JSON samples per case validate output counts before reporting costs; 67 examples, 0 failures, 0 errors, 0 pending. |
| 78 | bound DTO namespace reference traversal | Deep generated namespace chains terminate without recursive stack growth; 68 examples, 0 failures, 0 errors, 0 pending. |
| 79 | respect JavaScript numeric key precision | Unsafe integer keys stay opaque and numeric literals follow JavaScript rounding; 69 examples, 0 failures, 0 errors, 0 pending. |
| 80 | index wide DTO metadata projections | Wide Pick/Omit metadata preserves ordering with indexed key membership; 70 examples, 0 failures, 0 errors, 0 pending. |
| 81 | flatten variadic DTO tuple item schemas | Unlabeled array and tuple rest elements retain scalar kinds; fixture uses verified Zod APIs; 71 examples, 0 failures, 0 errors, 0 pending. |
| 82 | add an independent parser test target | The parser suite runs without application setup through just test-typescript; 581 examples, 0 failures, 0 errors, 0 pending. |
| 83 | record analyzer validation results | Paired six-case benchmarks, scoped fixture comparison, source review, and final parser suite; 581 examples, 0 failures, 0 errors, 0 pending. |
| 84 | constrain spec compiler memory | Latest main integrated; compiler-only YAML changes, 10 CI scheduling/cache tests, 581 parser examples, and full formatting/lint passed; completed local full suite and idle benchmarks recorded. |
| 85 | lower image compiler memory | Two ARM64 allocation failures reproduced; CI-only single-module compilation preserves release defaults and coverage; YAML checks, 10 CI tests, formatting, and lint passed. |
