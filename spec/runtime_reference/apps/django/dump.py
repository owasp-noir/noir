import json
import re
import sys

import django
from django.urls import URLPattern, URLResolver, get_resolver


def paths(patterns, prefix="/"):
    for pattern in patterns:
        path = prefix + str(pattern.pattern)
        if isinstance(pattern, URLResolver):
            yield from paths(pattern.url_patterns, path)
        elif isinstance(pattern, URLPattern):
            # DRF ViewSet callbacks carry the route-specific mapping.
            callback = pattern.callback
            if actions := getattr(callback, "actions", None):
                methods = actions
            else:
                view = callback.view_class
                methods = (
                    method for method in view.http_method_names
                    if hasattr(view, method) and method != "options"
                )
            path = re.sub(r"<(?:[^:<>]+:)?([^<>]+)>", r"{\1}", path)
            for method in methods:
                yield {"method": method.upper(), "path": path}


if sys.argv[1:] == ["--version"]:
    print(django.get_version())
else:
    django.setup()
    print(json.dumps(sorted(paths(get_resolver().url_patterns), key=lambda row: (row["path"], row["method"]))))
