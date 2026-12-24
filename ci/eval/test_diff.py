#!/usr/bin/env python3
"""Parity and regression tests for ci/eval/diff.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import diff as eval_diff  # noqa: E402


class DiffParityTest(unittest.TestCase):
    def test_diff_parity_and_sorting(self) -> None:
        before = {
            "zeta.x86_64-linux": {"out": "/nix/store/aaaa-zeta"},
            "alpha.x86_64-linux": {
                "out": "/nix/store/bbbb-alpha",
                "dev": "/nix/store/cccc-alpha-dev",
            },
            "removed-pkg.x86_64-linux": {"out": "/nix/store/dddd-removed"},
            "reused-output-src.x86_64-linux": {"out": "/nix/store/eeee-shared"},
            "unchanged.x86_64-linux": {"out": "/nix/store/ffff-unchanged"},
            "empty-outputs.x86_64-linux": {},
        }
        after = {
            # Unchanged
            "unchanged.x86_64-linux": {"out": "/nix/store/ffff-unchanged"},
            # Changed output -> changed AND rebuild
            "zeta.x86_64-linux": {"out": "/nix/store/1111-zeta-new"},
            # Changed to an output path already present in `before` -> changed, NOT rebuild
            "alpha.x86_64-linux": {"out": "/nix/store/eeee-shared"},
            # Added with brand new output -> added AND rebuild
            "beta.x86_64-linux": {"out": "/nix/store/2222-beta"},
            # Added reusing an output path from `before` -> added, NOT rebuild
            "alias-reuse.x86_64-linux": {"out": "/nix/store/ffff-unchanged"},
            # Empty outputs in after -> NOT rebuild
            "empty-outputs.x86_64-linux": {},
            # Single-component attribute (no platform suffix)
            "release-checks": {"out": "/nix/store/3333-release-checks"},
        }

        result = eval_diff.compute_diff(before, after)
        self.assertEqual(
            result,
            {
                "added": [
                    "alias-reuse.x86_64-linux",
                    "beta.x86_64-linux",
                    "release-checks",
                ],
                "changed": [
                    "alpha.x86_64-linux",
                    "zeta.x86_64-linux",
                ],
                "rebuilds": [
                    "beta.x86_64-linux",
                    "release-checks",
                    "zeta.x86_64-linux",
                ],
                "removed": [
                    "removed-pkg.x86_64-linux",
                    "reused-output-src.x86_64-linux",
                ],
            },
        )
        # Verify lexicographical ordering of every list
        for key, values in result.items():
            self.assertEqual(values, sorted(values), f"{key} is not sorted")

    def test_extract_maintainers_edge_cases(self) -> None:
        meta = {
            # Multi-component attrpath
            "python312Packages.numpy.x86_64-linux": {
                "maintainers": [
                    {"github": "alice", "githubId": 101},
                    {"github": "bob", "githubId": 202},
                ],
            },
            # Top-level attrpath
            "hello.x86_64-linux": {
                "maintainers": [{"github": "carol", "githubId": 303}],
            },
            # No platform suffix (no dot) -> package == "" -> filtered out
            "release-checks": {
                "maintainers": [{"github": "dave", "githubId": 404}],
            },
            # Leading dot -> package == "" -> filtered out
            ".x86_64-linux": {
                "maintainers": [{"github": "eve", "githubId": 505}],
            },
            # Empty maintainers list -> filtered out
            "unmaintained.x86_64-linux": {
                "maintainers": [],
            },
            # Missing maintainers key -> defaults to [] and is filtered out
            "no-maintainers-key.x86_64-linux": {
                "description": "No maintainers field",
            },
        }

        result = eval_diff.extract_maintainers(meta)
        self.assertEqual(
            result,
            [
                {"maintainers": [303], "package": "hello"},
                {"maintainers": [101, 202], "package": "python312Packages.numpy"},
            ],
        )

    def test_extract_maintainers_missing_key_defaults_to_empty(self) -> None:
        meta = {
            "p.x86_64-linux": {"description": "missing maintainers key"},
        }
        self.assertEqual(eval_diff.extract_maintainers(meta), [])

    def test_extract_maintainers_rejects_null_and_non_list(self) -> None:
        for bad_value in [None, "alice", 123, True, {"githubId": 1}]:
            with self.subTest(maintainers=bad_value):
                meta = {
                    "p.x86_64-linux": {
                        "maintainers": bad_value,
                    },
                }
                with self.assertRaises(TypeError):
                    eval_diff.extract_maintainers(meta)

    def test_cli_fails_on_null_maintainers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bp = root / "before-paths.json"
            ap = root / "after-paths.json"
            am = root / "after-meta.json"
            diff_out = root / "diff.json"
            maint_out = root / "maintainers.json"

            bp.write_text("{}", encoding="utf-8")
            ap.write_text("{}", encoding="utf-8")
            am.write_text(
                json.dumps({"p.x86_64-linux": {"maintainers": None}}),
                encoding="utf-8",
            )

            proc = subprocess.run(
                [
                    sys.executable,
                    str(Path(__file__).resolve().parent / "diff.py"),
                    str(bp),
                    str(ap),
                    str(am),
                    str(diff_out),
                    str(maint_out),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("TypeError", proc.stderr)

    def test_cli_end_to_end_and_combine_jq_compatibility(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for system, extra_pkg in [
                ("x86_64-linux", "linux-only"),
                ("aarch64-darwin", "darwin-only"),
            ]:
                before_paths = {
                    f"hello.{system}": {"out": f"/nix/store/old-hello-{system}"},
                    f"oldpkg.{system}": {"out": f"/nix/store/old-pkg-{system}"},
                }
                after_paths = {
                    f"hello.{system}": {"out": f"/nix/store/new-hello-{system}"},
                    f"{extra_pkg}.{system}": {"out": f"/nix/store/new-{extra_pkg}-{system}"},
                }
                after_meta = {
                    f"hello.{system}": {
                        "maintainers": [{"githubId": 10}, {"githubId": 20}],
                    },
                    f"{extra_pkg}.{system}": {
                        "maintainers": [{"githubId": 30}],
                    },
                    "release-checks": {
                        "maintainers": [{"githubId": 99}],
                    },
                }

                sys_dir = root / system
                sys_dir.mkdir()
                bp = sys_dir / "before-paths.json"
                ap = sys_dir / "after-paths.json"
                am = sys_dir / "after-meta.json"
                diff_out = sys_dir / "diff.json"
                maint_out = sys_dir / "maintainers.json"

                bp.write_text(json.dumps(before_paths), encoding="utf-8")
                ap.write_text(json.dumps(after_paths), encoding="utf-8")
                am.write_text(json.dumps(after_meta), encoding="utf-8")

                rc = eval_diff.main(
                    ["diff.py", str(bp), str(ap), str(am), str(diff_out), str(maint_out)]
                )
                self.assertEqual(rc, 0)

                # Compact JSON byte-parity check (no spaces after ':' or ',', sorted keys)
                raw_diff = diff_out.read_text(encoding="utf-8")
                self.assertEqual(
                    raw_diff,
                    json.dumps(
                        json.loads(raw_diff),
                        sort_keys=True,
                        separators=(",", ":"),
                        ensure_ascii=False,
                    ),
                )
                raw_maint = maint_out.read_text(encoding="utf-8")
                self.assertEqual(
                    raw_maint,
                    json.dumps(
                        json.loads(raw_maint),
                        sort_keys=True,
                        separators=(",", ":"),
                        ensure_ascii=False,
                    ),
                )

            # Verify exact jq queries used by `ci/eval/default.nix` (`combine`)
            diff_files = sorted(root.glob("*/diff.json"))
            combined_diff_proc = subprocess.run(
                [
                    "jq",
                    "-s",
                    """
                    reduce .[] as $item ({}; {
                      added: (.added + $item.added),
                      changed: (.changed + $item.changed),
                      removed: (.removed + $item.removed),
                      rebuilds: (.rebuilds + $item.rebuilds)
                    })
                    """,
                    *[str(p) for p in diff_files],
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            combined_diff = json.loads(combined_diff_proc.stdout)
            self.assertEqual(
                combined_diff,
                {
                    "added": [
                        "darwin-only.aarch64-darwin",
                        "linux-only.x86_64-linux",
                    ],
                    "changed": [
                        "hello.aarch64-darwin",
                        "hello.x86_64-linux",
                    ],
                    "removed": [
                        "oldpkg.aarch64-darwin",
                        "oldpkg.x86_64-linux",
                    ],
                    "rebuilds": [
                        "darwin-only.aarch64-darwin",
                        "hello.aarch64-darwin",
                        "hello.x86_64-linux",
                        "linux-only.x86_64-linux",
                    ],
                },
            )

            maint_files = sorted(root.glob("*/maintainers.json"))
            combined_maint_proc = subprocess.run(
                [
                    "jq",
                    "-s",
                    """
                    add | group_by(.package) | map({
                      key: .[0].package,
                      value: map(.maintainers) | flatten | unique
                    }) | from_entries
                    """,
                    *[str(p) for p in maint_files],
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            combined_maint = json.loads(combined_maint_proc.stdout)
            self.assertEqual(
                combined_maint,
                {
                    "darwin-only": [30],
                    "hello": [10, 20],
                    "linux-only": [30],
                },
            )


if __name__ == "__main__":
    unittest.main()
