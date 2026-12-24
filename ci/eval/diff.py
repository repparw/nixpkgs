#!/usr/bin/env python3
"""Compute attrpath diff and target-branch maintainer map from eval JSON outputs."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any


def compute_diff(
    old: dict[str, dict[str, str]],
    new: dict[str, dict[str, str]],
) -> dict[str, list[str]]:
    """Compute added, removed, changed, and rebuilds keys between two paths maps.

    Matches the semantics of the previous Nix implementation:
    - added: keys only in `new`
    - removed: keys only in `old`
    - changed: keys in both `old` and `new` with different output mappings
    - rebuilds: keys in `new` with at least one output path absent from all values in `old`
    All output lists are sorted lexicographically to match `lib.attrNames`.
    """
    old_outputs = {output for pkg in old.values() for output in pkg.values()}

    return {
        "added": sorted(k for k in new if k not in old),
        "changed": sorted(k for k, v in old.items() if k in new and v != new[k]),
        "rebuilds": sorted(
            k
            for k, pkg in new.items()
            if any(output not in old_outputs for output in pkg.values())
        ),
        "removed": sorted(k for k in old if k not in new),
    }


def extract_maintainers(meta: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    """Extract per-package maintainer GitHub IDs from after meta.json.

    Drops the trailing `.`-separated platform suffix from each key, collects
    `githubId` values from `meta.maintainers`, and filters out entries with an
    empty package name or empty maintainers list. Output order follows
    lexicographically sorted `meta` keys to match `lib.mapAttrsToList`.
    """
    result: list[dict[str, Any]] = []
    for key in sorted(meta):
        if "." not in key:
            continue
        package = key.rsplit(".", 1)[0]
        if not package:
            continue
        raw_maintainers = meta[key].get("maintainers", [])
        if not isinstance(raw_maintainers, list):
            raise TypeError(
                f"Expected a list for maintainers of {key!r}, "
                f"got {type(raw_maintainers).__name__}"
            )
        if not raw_maintainers:
            continue
        result.append(
            {
                "maintainers": [m["githubId"] for m in raw_maintainers],
                "package": package,
            }
        )
    return result


def write_compact_json(path: Path, data: Any) -> None:
    """Write compact JSON with sorted keys matching Nix `builtins.toJSON`."""
    with path.open("w", encoding="utf-8") as fh:
        json.dump(data, fh, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def main(argv: list[str]) -> int:
    if len(argv) != 6:
        print(
            f"Usage: {argv[0]} <before_paths.json> <after_paths.json> "
            "<after_meta.json> <diff_out.json> <maintainers_out.json>",
            file=sys.stderr,
        )
        return 2

    before_paths_file, after_paths_file, after_meta_file, diff_out, maintainers_out = (
        Path(arg) for arg in argv[1:]
    )

    with before_paths_file.open("r", encoding="utf-8") as fh:
        before_attrs = json.load(fh)
    with after_paths_file.open("r", encoding="utf-8") as fh:
        after_attrs = json.load(fh)

    diff_attrs = compute_diff(before_attrs, after_attrs)
    write_compact_json(diff_out, diff_attrs)

    # Free paths dicts before loading the larger meta.json.
    del before_attrs, after_attrs

    with after_meta_file.open("r", encoding="utf-8") as fh:
        meta = json.load(fh)

    maintainers = extract_maintainers(meta)
    write_compact_json(maintainers_out, maintainers)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
