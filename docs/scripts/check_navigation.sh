#!/usr/bin/env bash
# Check the built site in one process, reading each page only once.
set -euo pipefail
exec python3 - "${1:-docs/public}" <<'PY'
from pathlib import Path
import re
import sys

public = Path(sys.argv[1])
docs = 0
errors = []


def edit_link_matches(html, source):
    # An existing file can still be the wrong page or translation.
    footer = html.partition('class="docs-article-footer"')[2].partition('</footer>')[0]
    links = re.findall(r'<a\b[^>]*\sclass="edit-link"[^>]*>', footer)
    expected = f"https://github.com/owasp-noir/noir/edit/main/docs/content/{source}"
    return len(links) == 1 and re.findall(r'\shref="([^"]*)"', links[0]) == [expected]


def platform_links_work(html):
    picker = html.partition('class="install-picker"')[2].partition('</fieldset>')[0]
    links = set(re.findall(r'<a href="#([^"]+)"', picker))
    headings = set(re.findall(r'<h3 id="([^"]+)"', html))
    return len(links) == 4 and links <= headings


for page in public.rglob("*.html"):
    if not page.is_file():
        continue
    html = page.read_text(encoding="utf-8")
    if 'id="drawerToggle"' in html and (
        'id="sidebar"' not in html or 'id="drawerScrim"' not in html
    ):
        errors.append(f"Missing mobile navigation in {page}")
    # A missing footer must not hide a document from the checks.
    if 'class="docs-article-footer"' not in html and 'class="sidebar-nav"' not in html:
        continue
    docs += 1
    path = page.relative_to(public)
    korean = path.parts[0] == "ko"
    if korean:
        path = path.relative_to("ko")
    stem = "_index" if '<ul class="section-list">' in html else "index"
    suffix = ".ko.md" if korean else ".md"
    source = path.with_name(stem + suffix).as_posix()
    if not edit_link_matches(html, source):
        errors.append(f"Expected exactly one edit link to {source} in {page}")
    chapter = path.parts[0]
    if f'data-chapter="{chapter}"' not in html:
        errors.append(f"Expected header for {chapter} in {page}")
    if path.as_posix() == "get_started/installation/index.html" and not platform_links_work(html):
        errors.append(f"Expected four working platform shortcuts in {page}")
    sidebars = re.findall(r'class="sidebar-nav".*?</nav>', html, re.DOTALL)
    if sum(nav.count('aria-current="page"') for nav in sidebars) != 1:
        errors.append(f"Expected exactly one current sidebar link in {page}")

if not docs or errors:
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(f"Navigation check failed ({docs} docs, {len(errors)} errors)")
print(f"Navigation OK: {docs} document pages")
PY
