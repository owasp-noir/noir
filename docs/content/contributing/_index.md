+++
title = "Contributing Guide"
description = "You can help OWASP Noir by reporting a bug, improving the documentation, or submitting a code change."
toc = true

[cascade]
toc = true
+++

## Report a bug

Search [GitHub Issues](https://github.com/owasp-noir/noir/issues) for the problem first. If you don't find a match, open a bug report with your operating system, Noir version, steps to reproduce, and the expected and actual results.

## Improve the documentation

Use **Edit this page on GitHub** to fix a typo or clarify an example. When you change the instructions, update both the English and Korean pages in `docs/content/`. Run `just docs-i18n-check` to check that every page has a translation.

## Submit a pull request

1. Fork the [Noir repository](https://github.com/owasp-noir/noir) and create a branch from `main`.
2. For documentation changes, preview both languages with `just docs-serve`. For code changes, follow [How to Build](@/development/how_to_build/index.md) and run `just test` and `just check`.
3. Open a pull request against `main`. Describe what changed, why, and how you checked it.

See the [repository guidelines](https://github.com/owasp-noir/noir/blob/main/.github/CONTRIBUTING.md) for details on testing and writing guest posts.
