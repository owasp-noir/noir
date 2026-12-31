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

The first 26 examples pass. The full 72-example focused matrix has
30 failures against the original parser, and 20 after these changes.
The shared plan cache retains at most 128 expression texts and stores no
lookup results or borrowed AST nodes. Compilation uses a 128-node and
16-level budget; input and resolved output remain limited to 4,096 bytes.
Failed plans are cached too, and the existing scan reset clears the cache.
