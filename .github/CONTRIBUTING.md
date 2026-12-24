# ❤️ Contribution Guidelines

Thank you for considering contributing to our project! Here are some guidelines to help you get started and ensure a smooth contribution process.

1. Fork and Code
- Begin by forking the repository.
- Write your code within your forked repository.

2. Pull Request
- Once your contribution is ready, create a Pull Request (PR) to the main branch of the main repository.
- Provide a clear and concise description of your changes in the PR.

3. Completion
- That's it! You're done. Await feedback and further instructions from the maintainers.

```mermaid
graph TD
    subgraph Forked Branches
        fork1["forked branch 1"]
        fork2["forked branch 2"]
        fork3["forked branch 3"]
    end
    fork1 --> main["main branch"]
    fork2 --> main
    fork3 --> main

    main --> deployments["documentation deployments (https://owasp-noir.github.io)"]

    main -->|release| homebrew["homebrew"]
    main -->|release| snapcraft["snapcraft"]
    main -->|release| docker["docker (ghcr)"]
```

## 🛠️ Building and Testing

No local toolchain? Open the repository in [GitHub Codespaces](https://codespaces.new/owasp-noir/noir). The dev container comes with Crystal, the build dependencies and `just`; pick a 4-core machine, then run `just build` and `just test`.

### Clone and Install Dependencies

```bash
# If you've forked this repository, clone https://github.com/<YOU>/noir instead
git clone https://github.com/owasp-noir/noir
cd noir
shards install
```

The commands below come in two forms. Use [`just`](https://github.com/casey/just) if you have it; the plain form does the same thing without it.

### Build

```bash
just build        # with just
shards build      # without (on Linux add --link-flags=-Wl,--no-export-dynamic)
# ./bin/noir
```

### Test

The whole suite takes a couple of minutes once it is built, and the first build takes longer. While you work, run only the tests your change touches, then run the whole suite once before you open a pull request.

**What your change touches**

| You changed | With `just` | Without |
|---|---|---|
| A tag rule (`src/tagger/rules/*.yml`) | `crystal run scripts/check_tag_rules.cr` | same |
| One framework's analyzer, fixture or tester | `just test-func-one javascript/hono` | `NOIR_SPEC_DATA_PATH=spec/functional_test/testers/javascript/hono_spec.yml crystal spec spec/functional_test/data_testers_spec.cr` (when the tester is a `.cr` file, `crystal spec` that file instead) |
| Several frameworks of one language | `just test-func-lang python` | `NOIR_SPEC_DATA_PATH=spec/functional_test/testers/python crystal spec spec/functional_test/data_testers_spec.cr spec/functional_test/testers/python` |
| A detector, tagger, output format or utility | `crystal spec spec/unit_test/tagger/taggers/pii_spec.cr` | same |

The unit spec for a file under `src/` sits at the matching path under `spec/unit_test/`.

If you expect to run tests many times, build the suite once and filter it. The binary reads fixtures and `.yml` testers at startup. After editing compiled sources or embedded YAML under `src/`, run `just spec-build` again.

`just test-unit` and `just test-func` run one half of the same suite as `just test`. The first build compiles both halves. To compile only one directory in isolation, use `crystal spec spec/unit_test` or `crystal spec spec/functional_test` (on Linux add `--link-flags=-Wl,--no-export-dynamic`).

On Unix with Python 3, `just test-func-one` and `just test-func-lang` reuse the most recent handwritten tester or language group in `bin/noir_focused_spec`. Switching to another Crystal target replaces that binary. YAML testers and languages with only YAML testers share `bin/noir_data_spec`. Both runners read YAML expectations and fixtures on every run.

On Unix with Python 3 and the default Crystal search path, `just spec-build`, `just test`, `just test-unit`, `just test-func`, `just test-random` and `just test-seed` reuse `bin/noir_spec` when the inputs match. Tests still run on every request. Set `NOIR_REBUILD_SPECS=1` on the recipe you run to force compilation, for example after changing system libraries. These recipes and both focused runners always compile when `CRYSTAL_PATH` is set, the input tree contains symbolic links, or Python 3 is unavailable.

```bash
just spec-build
./bin/noir_spec -e "[fixtures/javascript/hono/]"   # that fixture's endpoint counts
./bin/noir_spec -e "::/users/:userId"              # the checks for one endpoint
./bin/noir_spec -e "PiiTagger"                     # a unit spec, by its describe text
```

`0 examples` means the filter matched nothing; it is not a pass.

**The whole suite**

```bash
just test         # with just
crystal spec      # without
```

### Lint

```bash
just check                    # check formatting and lint
NOIR_LINT_CACHE=0 just check  # force a full lint run
just fix                      # fix what can be fixed automatically
```

`just check` always checks formatting. It reuses clean Ameba results from
`bin/ameba-clean.json` when the file path, contents, linter binary and
`.ameba.yml` match. Failed files run again on every check. The first run
expands rule exclusions once and inspects files in batches of up to 96 to
limit memory use. With a cache, the linter still reads every file to check
its contents but retains only the sources that need inspection. Pull
requests and merge queues reuse clean results from `main`. Pushes to `main`,
manual CI runs and `just fix` check every file when lint runs.

Without `just`:

```bash
crystal tool format
crystal run lib/ameba/bin/ameba.cr -- --fix
```

## 🧭 Code Structure

- spec:
  - unit_test: Unit test codes, mirroring the layout of `src`.
  - functional_test: Functional test codes.
- src: Contains the source code.
  - analyzer: Code analyzers for Endpoint URL and Parameter analysis.
  - detector: Code for language and framework identification.
  - models: Contains everything related to models, such as classes and structures.
- noir.cr: Main file and command-line parser.

### Adding a new detector or analyzer

Noir's analyzer stack is a three-layer design (language engine → route extractor → framework adapter). Before adding a new detector/analyzer, read:

**📖 [Analyzer Architecture](https://owasp-noir.github.io/noir/development/analyzer_architecture/)**

The doc covers how the layers fit together, which engines and extractors already exist, the two supported engine shapes, and a step-by-step walkthrough of adding a new framework (Hertz as the worked example).

Feel free to reach out to us if you have any questions or need further assistance!

## Document Contributing

Please note that [our web page](https://owasp-noir.github.io/noir/) operates based on the main branch. If you make any changes, kindly send a Pull Request (PR) to the main branch.

To ensure a smooth integration of your contributions, please follow these steps:

* Fork the repository and create your feature branch from main.
* Make your changes, ensuring they are thoroughly tested.
* Submit your PR to the main branch for review.

By doing so, you'll help us keep our project up-to-date and well-organized. Your efforts are greatly appreciated, and we're excited to see what you'll bring to the project!

### Setting up the Documentation Site

To set up the documentation site locally, follow these steps:

#### Install Hwaro

> https://hwaro.hahwul.com/start/installation/

#### Serve the Documentation Site

After installing Hwaro, you can serve the documentation site locally using the following Just task:

```sh
just docs-serve

# or

just ds
```

This will start a local server, and you can view the documentation by navigating to http://localhost:3000 in your web browser.

## ✍️ Writing for the Blog

Noir runs a small experimental blog under [`/blog/`](https://owasp-noir.github.io/noir/blog/) — a space for release deep dives, performance write-ups, framework coverage notes, design rationale, and tips that don't fit in a changelog. **Guest posts from the community are welcome** — case studies, CI integrations, framework analyses, debugging stories.

### Post layout

Each post needs both an English and a Korean version in the same directory under `docs/content/blog/`.

```
docs/content/blog/<post-slug>/
├── index.md           # English version
└── index.ko.md        # Korean version
```

The slug becomes the URL (`/blog/<post-slug>/`). Use lowercase, hyphen-separated words.

### Front matter

```toml
+++
title = "Your post title"
description = "One-line summary used in OG cards and the post card on /blog/."
date = "2026-05-17"
tags = ["release", "performance"]
authors = ["<your-slug>"]
template = "blog_post"
+++

Your markdown content starts here.
```

- `authors` is the taxonomy field — each string must match a key in [`docs/data/authors.yaml`](../docs/data/authors.yaml). Multiple authors are allowed (`authors = ["a", "b"]`).
- `template = "blog_post"` is required so the post uses the blog layout instead of the default docs page.
- `tags` are optional but help discoverability.

### Registering yourself as an author

Add an entry to `docs/data/authors.yaml`:

```yaml
<your-slug>:
  name: Your Display Name
  role: "Guest Writer"                 # any short role / title you like
  bio: "One sentence about you."
  image: https://github.com/<gh-handle>.png
  links:
    - kind: github
      handle: <gh-handle>
      url: https://github.com/<gh-handle>
    # Add as many as you want — twitter, x, mastodon, bluesky,
    # linkedin, email, website (fallback for any other URL).
```

The `team: true` flag is reserved for official Noir maintainers and renders a "Team" badge — leave it off for guest entries. The same registry powers `/authors/<slug>/` (your profile page) and the author card on every post you write.

### Preview locally

Run these commands from the repository root. The site deployment stops before the build if either language is missing.

```sh
bash docs/scripts/check_doc_parity.sh
just docs-serve  # or: just ds
```

Then open http://localhost:3000/blog/ and `http://localhost:3000/authors/<your-slug>/` to see your post and profile.

### Submit

Open a PR with your post + author entry — same flow as any other change. The `📝 blog` label gets attached automatically.
