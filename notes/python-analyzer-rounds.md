# Python analyzer accuracy and resource rounds

Base: `c0932b9b6`, fetched from `origin/main` before branching to
`fix/python-analyzer-accuracy-performance`.

A round is one separately checked behavior or resource investigation.
Related rounds share implementation commits and focused test builds.
Only fixed examples written for these checks are executed by a Python oracle;
the analyzer does not execute scanned Python code.

| Round | Investigation | Evidence |
| --- | --- | --- |
| 1 | Bound values returned by a request-key lookup. | Focused oversized-value regression. |
| 2 | Keep numeric tokens out of the identifier fast path. | Integer with a misleading lookup entry stays unresolved. |
| 3 | Normalize whitespace in attribute references. | Spaced attribute resolves to the same key. |
| 4 | Preserve Unicode identifiers. | Korean identifier control. |
| 5 | Preserve Unicode qualified identifiers. | Korean namespace control. |
| 6 | Re-evaluate a cached expression after assignment. | Same syntax, changed value. |
| 7 | Re-evaluate cached syntax in each lexical scope. | Same syntax, independent lookups. |
| 8 | Allow an unresolved name to become known. | No memoized evaluation result. |
| 9 | Allow a missing helper to become available. | Helper resolver remains per call. |
| 10 | Read helper globals at evaluation time. | Mutated helper namespace control. |
| 11 | Reject malformed expressions before lookup. | Repeated malformed syntax makes no lookup calls. |
| 12 | Clear expression plans at scan reset. | Shared reset preserves new-scan values. |
| 13 | Resolve a join separator from a known name. | Named-separator regression. |
| 14 | Resolve a concatenated separator. | Concatenation before joining. |
| 15 | Resolve a concrete interpolated separator. | F-string separator regression. |
| 16 | Unwrap a parenthesized list supplied to join. | Parenthesized-sequence regression. |
| 17 | Ignore comments between sequence elements. | Comment-bearing join control. |
| 18 | Preserve the empty result of joining an empty tuple. | Empty-sequence control. |
| 19 | Resolve names inside a joined sequence. | Independent separator and element lookups. |
| 20 | Retain nested literal joins. | Nested-join compatibility control. |
| 21 | Keep unknown separator objects opaque. | Unknown-object rejection. |
| 22 | Reject bytes separators for text keys. | Bytes/text rejection. |
| 23 | Reject keyword arguments to str.join. | Invalid-signature rejection. |
| 24 | Reject an unknown unpacked sequence. | Starred-sequence rejection. |
| 25 | Bound a symbol-supplied separator. | Oversized-separator regression. |
| 26 | Check total join size before appending. | Combined-output bound. |
| 27 | Select one character from a concrete string. | Positive index regression. |
| 28 | Index Unicode strings by characters. | Korean character selection. |
| 29 | Select a character with a negative index. | Negative-index regression. |
| 30 | Select a fully known tuple element. | Tuple-selector regression. |
| 31 | Select a fully known list element. | List-selector regression. |
| 32 | Select a string-keyed literal dictionary value. | Dictionary-selector regression. |
| 33 | Honor the last duplicate dictionary key. | Duplicate-key regression. |
| 34 | Slice a known string with an omitted start. | Prefix-slice regression. |
| 35 | Slice with a negative start and omitted stop. | Suffix-slice regression. |
| 36 | Slice Unicode strings by characters. | Unicode slice regression. |
| 37 | Reject an out-of-range character index. | Bounds rejection. |
| 38 | Do not partially resolve a dictionary with unknown values. | Unknown-value rejection. |
| 39 | Reject a runtime-computed numeric index. | Unknown-index rejection. |
| 40 | Do not assume a runtime collection is a literal. | Unknown-collection rejection. |
| 41 | Do not coerce floating-point indices. | Float-index rejection. |
| 42 | Keep boolean indexing outside the supported subset. | Boolean-index rejection. |
| 43 | Resolve raw f-string content without decoding its backslash. | Raw interpolation regression. |
| 44 | Decode Python escapes in normal f-string text. | Newline escape regression. |
| 45 | Collapse escaped f-string braces before decoding text. | Escaped-brace regression. |
| 46 | Resolve concatenation inside an interpolation. | Compound-field regression. |
| 47 | Resolve a literal expression inside an interpolation. | Literal-field regression. |
| 48 | Resolve a known join inside an interpolation. | Join-field regression. |
| 49 | Preserve multiline interpolated text. | Triple-quoted control. |
| 50 | Allow !s only for already resolved strings. | String-conversion regression. |
| 51 | Preserve adjacent f-string evaluation. | Adjacent-string control. |
| 52 | Decode an escaped quote in interpolated text. | Escaped-quote regression. |
| 53 | Preserve an empty interpolated string. | Empty-value control. |
| 54 | Keep Python repr conversion opaque. | Unsupported-conversion control. |
| 55 | Keep format specifications opaque. | Unsupported-format control. |
| 56 | Keep debug interpolation opaque. | Debug-field control. |
| 57 | Keep unresolved interpolations opaque. | Unknown-field control. |
| 58 | Bound the completed interpolation. | Repeated-value output bound. |
| 59 | Bound expression input before parsing. | Input-size control. |
| 60 | Bound nested expression compilation and evaluation. | Depth-budget control. |
| 61 | Resolve helpers with multiple namespace components. | Qualified-helper regression. |
| 62 | Bind reordered helper keywords by name. | Keyword-order control. |
| 63 | Reject duplicate helper formal parameters. | Invalid-signature regression. |
| 64 | Reject positional arguments after keywords. | Invalid-call regression. |
| 65 | Reject duplicate call keywords. | Duplicate-keyword control. |
| 66 | Keep variadic helper signatures opaque. | Positional-rest and keyword-rest controls. |
| 67 | Respect a helper parameter shadowing a global namespace. | Attribute-shadowing control. |
| 68 | Keep descriptor-bearing type namespaces opaque. | Descriptor control. |
| 69 | Resolve a selected literal before helper forwarding. | Selected-argument regression. |
| 70 | Respect a local binding that hides a helper. | Local-shadowing control. |
| 71 | Do not recursively invoke helper arguments. | Nested-helper control. |
| 72 | Do not execute recursive helper returns. | Recursive-return control. |

| 73 | Resolve named-separator module constants. | Source-index module key regression. |
| 74 | Propagate literal selectors through request events. | Module and direct dictionary selections reach their request fields. |
| 75 | Preserve request-local bindings when sharing expression plans. | Handler shadowing and reassignment controls. |

The first 26 examples pass. The full 72-example focused matrix has
30 failures against the original parser, and 20 after these changes.
The shared plan cache retains at most 128 expression texts and stores no
lookup results or borrowed AST nodes. The cache retains at most 8,192 syntax nodes across its entries. The resolver
caps expression input and resolved output at 4,096 bytes, with a 16-level
compilation and evaluation depth limit.
Failed plans are cached too, and the existing scan reset clears the cache.

All 18 selector examples pass, including tuple-index and slice-bound review
controls. Dictionary selection evaluates each member conservatively, honors
the last duplicate key, and avoids allocating pair arrays during evaluation.

All 18 interpolation examples pass. Text escapes use the existing Python
decoder; doubled braces are collapsed before decoding, and only concrete
string expressions and the string-only !s conversion are accepted.

The 12 helper validation examples pass. All 74 focused examples now pass;
the original 72-example matrix had 30 failures on the unchanged base parser.

The broader Python parser group passes 811 examples. Cache controls cover
1,000 distinct expressions, worker-local lookups, scan reset, and a valid
200-element join. Cache accounting evicts old plans to admit large valid
expressions; leaf plans share empty storage.
