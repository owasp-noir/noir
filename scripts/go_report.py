"""Read the fields used by the two Go evaluation scripts from a v1 JSON report."""

import json


def _text(record, key, context):
    if not isinstance(record, dict) or not isinstance(record.get(key), str):
        raise ValueError(f"{context}: expected a string for {key}")
    return record[key]


def _unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError(f"duplicate key {key!r}")
        obj[key] = value
    return obj


def _invalid_constant(value):
    raise ValueError(f"invalid constant {value}")


def read_rows(raw, context):
    """Reject ambiguous JSON before extracting rows. Keep duplicate array entries."""
    try:
        report = json.loads(raw, object_pairs_hook=_unique_object, parse_constant=_invalid_constant)
    except ValueError as error:
        raise ValueError(f"{context}: invalid JSON report: {error}") from error
    return report_rows(report, context)


def report_rows(report, context):
    """Yield method, URL and (name, source) pairs, preserving duplicates."""
    version = report.get("schema_version") if isinstance(report, dict) else None
    if type(version) is not int or version != 1:
        raise ValueError(f"{context}: expected a v1 JSON report")
    if report.get("errors") != []:
        raise ValueError(f"{context}: expected an empty errors array, got {report.get('errors')!r}")
    if not isinstance(report.get("endpoints"), list):
        raise ValueError(f"{context}: expected an endpoints array")
    for index, endpoint in enumerate(report["endpoints"]):
        location = f"{context}: endpoints[{index}]"
        method = _text(endpoint, "method", location)
        url = _text(endpoint, "url", location)
        if not isinstance(endpoint.get("params"), list):
            raise ValueError(f"{location}: expected a params array")
        params = [(_text(p, "name", location), _text(p, "param_type", location)) for p in endpoint["params"]]
        yield method, url, params
