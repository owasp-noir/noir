# Request contract fixture

From the repository root, run `just build` and `just spec-build`, then run
`./bin/noir_spec -e "OpenAPI contract comparison"` for the comparison specs.
`./bin/noir_spec -e "noir compare"` exercises the built command.

`app.py` and `selected.yaml` agree on GET /ready. The order paths use different
variable names. Their currency requirements and quantity types disagree,
and each side has one extra field. GET /items/{key} has two candidates.
Only the implementation has GET /local and only the contract has GET /remote.

`unrelated.json` adds a parameter to GET /ready in a normal scan.
It must have no effect on the selected contract.
