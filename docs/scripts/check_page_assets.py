#!/usr/bin/env python3
"""After hwaro build, verify that each page loads only the features it uses."""

from pathlib import Path
import re
import sys


def check_assets(html):
    # Match rendered markup independently of the template flags. In particular,
    # playground panels come from a template, not from Markdown content.
    highlight = bool(re.search(r'<pre\b[^>]*>\s*<code\b[^>]*class="[^"]*\blanguage-', html))
    expected = {
        "assets/js/highlight.min.js": highlight,
        "assets/css/highlight/atom-one-dark.min.css": highlight,
        "js/code.js": 'class="prose' in html or 'data-copy-code' in html,
        "js/toc.js": 'class="docs-toc"' in html,
        "js/reveal.js": " data-reveal" in html,
        "js/mermaid.js": '<pre class="mermaid"' in html,
    }
    urls = re.findall(r'<(?:script|link)\b[^>]*\b(?:src|href)="([^"?#]+)', html)
    for asset, needed in expected.items():
        count = sum(url.endswith("/" + asset) for url in urls)
        if count != int(needed):
            yield f"{asset} expected {int(needed)}, found {count}"


def main(public):
    pages = 0
    errors = 0
    for page in public.rglob("*.html"):
        pages += 1
        for message in check_assets(page.read_text(encoding="utf-8")):
            print(f"{page} {message}", file=sys.stderr)
            errors += 1
    if not pages or errors:
        sys.exit(f"Asset check failed ({pages} pages, {errors} errors)")
    print(f"Page assets OK: {pages} pages")


if __name__ == "__main__":
    main(Path(sys.argv[1] if len(sys.argv) > 1 else "docs/public"))
