#!/usr/bin/env bash
# After hwaro build, check the mobile menu targets on every layout and
# require each translated document to appear exactly once in the sidebar.
set -euo pipefail

public=${1:-docs/public}
public=${public%/}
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
  path=${page#"$public"/}
  path=${path#ko/}
  chapter=${path%%/*}
  if ! grep -Fq "data-chapter=\"$chapter\"" "$page"; then
    echo "Expected header for $chapter in $page" >&2
    errors=$((errors + 1))
  fi
  # Guide headings are localized, so verify the shortcuts in each translation.
  if [[ $path == get_started/installation/index.html ]]; then
    if ! awk -F'"' '
      /class="install-picker"/ { picker = 1 }
      /<\/fieldset>/ { picker = 0 }
      picker && /<a href="#/ { targets[substr($2, 2)] = 1 }
      /<h3 id="/ { headings[$2] = 1 }
      END {
        for (id in targets) if (!(id in headings)) exit 1
        if (length(targets) != 4) exit 1
      }' "$page"; then
      echo "Expected four working platform shortcuts in $page" >&2
      errors=$((errors + 1))
    fi
  fi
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
