# Noir Playground

Hwaro renders the sample sources and saved scans from `docs/data/playground.json`
into both language pages. The Output Formats guide uses the first project
to compare commands and results. Visitors can switch between results
without sending source code to a server. Building the site only requires Hwaro.

## Refresh the examples

Run `just docs-playground` from the repository root. This builds Noir and runs
`generate.py` with Python 3. The generator scans each sample directory from
`docs/tools/playground/` with a temporary Noir home. It captures stdout with
logs and color disabled and indents JSON for display. The cURL examples use
the reserved host `api.example`. Neither the apps nor the requests are run.

Keep one source file per sample. To add a sample, list its path, framework
and language in `PROJECTS`. For a new format, add its CLI name, label and
highlight.js language to `FORMATS`. Commit the refreshed JSON with the change.

## Check the Playground

From the repository root, use a current `bin/noir` to verify the saved results.

```sh
python3 docs/tools/playground/generate.py --check
hwaro serve -i docs -p 3100 --base-url http://127.0.0.1:3100
```

With Node.js, Playwright and Chromium available, run the browser check in a
second terminal. Pass a different base URL as the first argument if needed.
Set `CHROMIUM` to use a system browser.

```sh
node docs/tools/playground/check.cjs
```

The check compares each displayed source and result to the saved data,
then verifies that reloading and switching languages preserve the selection.
It also steps through the Output Formats example with the arrow keys and
checks each command and result against the same data with JavaScript on and off.
