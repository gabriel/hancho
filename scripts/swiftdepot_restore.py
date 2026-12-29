"""Consume SwiftDepot's public restore result under Hancho's worktree lock."""

import json
import os
from pathlib import Path
import re
import subprocess


def parse_report(data, derived):
    try:
        report = json.loads(data)
        version = report["schema_version"]
        if type(version) is not int or version != 1:
            raise ValueError(f"unsupported schema version {version!r}")
        fingerprint = report["fingerprint"]
        if not re.fullmatch("[0-9a-f]{64}", fingerprint):
            raise ValueError("invalid dependency fingerprint")
        path = Path(report["packages_path"])
        scratch = (derived / "Packages").resolve()
        if not path.is_absolute() or scratch not in path.resolve().parents or not path.is_dir():
            raise ValueError("expected a private package directory inside the worktree scratch path")
        return path, fingerprint
    except (KeyError, TypeError, ValueError, OSError) as error:
        raise SystemExit(f"Invalid SwiftDepot restore result: {error}") from error


def read_report(derived):
    return parse_report((derived / "swiftdepot.json").read_bytes(), derived)


def restore(derived, *, offline=False):
    cache = Path(os.environ["HANCHO_SWIFTDEPOT_CACHE"])
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    command = ["swiftdepot", "--json", "--cache", cache,
               "--scratch", derived / "Packages", *(["--offline"] if offline else []),
               "xcode", "Hancho.xcodeproj", "--scheme", "Hancho"]
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE)
    except FileNotFoundError:
        raise SystemExit("SwiftDepot is missing. Run mise install or use mise build-xcode.") from None
    if result.returncode:
        raise SystemExit(result.returncode)
    path, _ = parse_report(result.stdout, derived)
    # Share the result with the build adapter and benchmark. Never infer a
    # cache key from a directory name or read SwiftDepot's private store.
    pending = derived / "swiftdepot.json.tmp"
    pending.write_bytes(result.stdout)
    pending.replace(derived / "swiftdepot.json")
    return path


if __name__ == "__main__":
    print(restore(Path(os.environ["HANCHO_DERIVED_DATA"])))
