#!/usr/bin/env python3
"""Local, non-building gate for external-reader changes.

Run from the repository root with the last *green* commit/tree, not the
latest failed push. Uses the same pinned Flutter SDK as Windows CI.
No SDK download, dependency resolution, build, or push is performed.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys


def git(*args: str) -> bytes:
    return subprocess.check_output(["git", *args])


def changed_dart(base: str) -> list[str]:
    tracked = git("diff", "--name-only", "--no-renames", "-z",
                  "--diff-filter=ACMRT", base, "--", "*.dart")
    untracked = git("ls-files", "--others", "--exclude-standard", "-z",
                    "--", "*.dart")
    paths = {p.decode("utf-8") for p in (tracked + untracked).split(b"\0") if p}
    return sorted(paths)


def run(args: list[str]) -> None:
    print("+", *args, flush=True)
    subprocess.run(args, check=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, help="Last green commit or tree")
    parser.add_argument("--flutter-sdk", type=Path, required=True,
                        help="Root directory of the already installed Flutter SDK")
    parser.add_argument("--flutter-version", required=True,
                        help="Exact Flutter version pinned by the validation workflow")
    args = parser.parse_args()
    try:
        if Path.cwd() != Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve():
            raise ValueError("Run from the repository root.")
        # Resolve once; compare against this exact tree even if a ref moves.
        base = git("rev-parse", "--verify", "--end-of-options", f"{args.base}^{{tree}}").decode().strip()
        files = changed_dart(base)
        print(f"Last-green tree: {base}; changed Dart files: {len(files)}", flush=True)
        run(["git", "diff", "--check", base, "--"])
        for file in files:
            if not Path(file).is_file():
                raise ValueError(f"Changed Dart file is missing: {file}")
        if not files:
            raise ValueError("No Dart changes; validate configuration/other changes separately.")
        suffix = ".bat" if sys.platform == "win32" else ""
        sdk_bin = args.flutter_sdk.resolve() / "bin"
        flutter, dart = sdk_bin / f"flutter{suffix}", sdk_bin / f"dart{suffix}"
        if not flutter.is_file() or not dart.is_file():
            raise ValueError(f"Pinned Flutter/Dart SDK unavailable at {sdk_bin}. DO NOT PUSH.")
        version = json.loads(subprocess.check_output([str(flutter), "--version", "--machine"]))
        if version.get("frameworkVersion") != args.flutter_version:
            raise ValueError(f"Flutter version mismatch: {version.get('frameworkVersion')}; "
                             f"expected {args.flutter_version}.")
        # The SDK parser checks syntax without writing formatted files.
        run([str(dart), "format", "--output=none", *[f"./{p}" for p in files]])
        if not Path(".dart_tool/package_config.json").is_file():
            raise ValueError("Dependencies are not resolved locally. DO NOT PUSH.")
        run([str(flutter), "analyze", "--no-pub", *[f"./{p}" for p in files]])
        tests = [p for p in files if p.startswith("test/") and p.endswith("_test.dart")]
        if tests:
            run([str(flutter), "test", "--no-pub", *[f"./{p}" for p in tests]])
        else:
            print("No changed test files; relevant existing tests must be checked separately.")
        print("Local syntax, analyzer and changed-test gate passed. "
              "Full Windows regression is still required; no build or push was performed.")
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Preflight blocked: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
