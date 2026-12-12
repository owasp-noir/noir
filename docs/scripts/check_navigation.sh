#!/usr/bin/env bash
# After hwaro build, check the mobile menu targets on every layout and
# require each translated document to appear exactly once in the sidebar.
set -euo pipefail

public=${1:-docs/public}
docs=0
errors=0
while IFS= read -r -d '' page; do
  if grep -q 'id="drawerToggle"' "$page" &&
     ! (grep -q 'id="sidebar"' "$page" && grep -q 'id="drawerScrim"' "$page"); then
    echo "Missing mobile navigation in $page" >&2
    errors=$((errors + 1))
  fi
  grep -q 'class="docs-article-footer"' "$page" || continue
  docs=$((docs + 1))
  if ! awk '/class="sidebar-nav"/, /<\/nav>/ { n += gsub(/aria-current="page"/, "") } END { exit n != 1 }' "$page"; then
    echo "Expected exactly one current sidebar link in $page" >&2
    errors=$((errors + 1))
  fi
done < <(find "$public" -type f -name '*.html' -print0)

if (( docs == 0 || errors > 0 )); then
  echo "Navigation check failed ($docs docs, $errors errors)" >&2
  exit 1
fi
echo "Navigation OK: $docs document pages"
