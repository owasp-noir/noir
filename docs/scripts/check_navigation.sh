#!/usr/bin/env bash
# Check the built site in one process, reading each page only once.
set -euo pipefail
exec python3 - "${1:-docs/public}" "${2:-docs/content}" <<'PY'
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

public = Path(sys.argv[1])
content = Path(sys.argv[2])
docs = 0
errors = []


class DocNavigation(HTMLParser):
    def __init__(self):
        super().__init__()
        self.footers = 0
        self.in_footer = False
        self.edit_links = []
        self.has_sidebar = False
        self.in_sidebar = False
        self.current_links = 0

    def handle_starttag(self, tag, attrs):
        if tag not in ("footer", "nav", "a"):
            return
        attr = dict(attrs)
        classes = (attr.get("class") or "").split()
        if tag == "footer":
            self.in_footer = "docs-article-footer" in classes
            if self.in_footer:
                self.footers += 1
        elif tag == "nav":
            self.in_sidebar = "sidebar-nav" in classes
            if self.in_sidebar:
                self.has_sidebar = True
        elif tag == "a":
            if self.in_sidebar and attr.get("aria-current") == "page":
                self.current_links += 1
            if self.in_footer and "edit-link" in classes:
                # Keep missing and repeated href attributes distinguishable.
                self.edit_links.append([v for k, v in attrs if k == "href"])

    def handle_endtag(self, tag):
        if tag == "footer":
            self.in_footer = False
        elif tag == "nav":
            self.in_sidebar = False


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
    nav = DocNavigation()
    nav.feed(html)
    nav.close()
    # A missing footer must not hide a document from the checks.
    if not nav.footers and not nav.has_sidebar:
        continue
    docs += 1
    path = page.relative_to(public)
    korean = path.parts[0] == "ko"
    if korean:
        path = path.relative_to("ko")
    suffix = ".ko.md" if korean else ".md"
    candidates = [path.with_name(stem + suffix).as_posix() for stem in ("index", "_index")]
    sources = [source for source in candidates if (content / source).is_file()]
    if len(sources) != 1:
        errors.append(f"Expected one source for {page} in {content}: {candidates}, found {sources}")
    elif nav.footers > 1:
        errors.append(f"Expected one article footer in {page}, found {nav.footers}")
    else:
        expected = f"https://github.com/owasp-noir/noir/edit/main/docs/content/{sources[0]}"
        if nav.edit_links != [[expected]]:
            errors.append(f"Expected exactly one edit link to {sources[0]} in {page}")
    chapter = path.parts[0]
    if f'data-chapter="{chapter}"' not in html:
        errors.append(f"Expected header for {chapter} in {page}")
    if path.as_posix() == "get_started/installation/index.html" and not platform_links_work(html):
        errors.append(f"Expected four working platform shortcuts in {page}")
    if nav.current_links != 1:
        errors.append(f"Expected exactly one current sidebar link in {page}")

if not docs or errors:
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(f"Navigation check failed ({docs} docs, {len(errors)} errors)")
print(f"Navigation OK: {docs} document pages")
PY
