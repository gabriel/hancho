"""Paired Hancho warm-cache timings in fresh, disposable Xcode workspaces."""

import argparse
import json
import os
from pathlib import Path
import platform
import re
from statistics import median
import subprocess
import sys
import tempfile
import time

from libraries import RESOLVED


def timed(args):
    start = time.perf_counter()
    try:
        result = subprocess.run(args, capture_output=True, text=True, check=True)
    except subprocess.CalledProcessError as error:
        print(error.stdout, error.stderr, file=sys.stderr)
        raise
    return time.perf_counter() - start, result.stdout


def verify(packages, locked):
    if RESOLVED.read_bytes() != locked:
        raise RuntimeError("Package.resolved changed during benchmark")
    for pin in json.loads(locked)["pins"]:
        repo = pin["location"].removesuffix(".git").split("/")[-1]
        directory = packages / "checkouts" / repo
        revision = subprocess.check_output(["git", "-C", directory, "rev-parse", "HEAD"], text=True)
        if revision.strip() != pin["state"]["revision"] or not (directory / "Package.swift").is_file():
            raise RuntimeError(f"Invalid checkout for {repo}")
    if not (packages / "artifacts/sparkle/Sparkle/Sparkle.xcframework/Info.plist").is_file():
        raise RuntimeError("Missing Sparkle binary artifact")


def measure(manager, root, locked, build):
    with tempfile.TemporaryDirectory(dir=root) as directory:
        derived = Path(directory)
        xcode = [
            "xcodebuild", "-project", "Hancho.xcodeproj", "-scheme", "Hancho",
            "-configuration", "Debug", "-destination", f"platform=macOS,arch={platform.machine()}",
            "-derivedDataPath", derived, "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
        ]
        if manager == "xcode":
            restore, _ = timed([*xcode, "-resolvePackageDependencies"])
            packages = derived / "SourcePackages"
        else:
            restore, path = timed([
                "scripts/swift-depot.sh", "--scratch", derived / "Packages",
                "xcode", "Hancho.xcodeproj", "--scheme", "Hancho",
            ])
            packages = Path(path.strip())
            xcode.extend([
                "-clonedSourcePackagesDirPath", packages, "COMPILATION_CACHE_ENABLE_CACHING=YES",
                f"COMPILATION_CACHE_CAS_PATH={os.environ['HANCHO_DEPOT_CACHE']}/CompilationCache.noindex",
            ])
        verify(packages, locked)
        result = {"restore": restore}
        if build:
            elapsed, log = timed([
                *xcode, f"HANCHO_BUILD_ACTIVE={Path.cwd()}", f"CARGO_TARGET_DIR={os.environ['CARGO_TARGET_DIR']}",
                "ONLY_ACTIVE_ARCH=YES", "CODE_SIGNING_ALLOWED=NO", "build",
            ])
            product = derived / "Build/Products/Debug/Hancho.app/Contents/MacOS/Hancho"
            if not os.access(product, os.X_OK):
                raise RuntimeError("Xcode did not build Hancho")
            verify(packages, locked)
            result.update(build=elapsed, total=restore + elapsed)
            if metrics := re.search(r"\d+ hits? / \d+ cacheable tasks", log):
                print(" ", metrics[0], flush=True)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--build", action="store_true", help="Also time unsigned Debug builds")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    locked = RESOLVED.read_bytes()
    root = Path(os.environ["HANCHO_DERIVED_DATA"]).parent
    samples = {"xcode": [], "depot": []}
    subprocess.run(["xcodebuild", "-version"], check=True)
    print("Priming both caches. Each sample gets new package and DerivedData directories.", flush=True)
    for index in range(args.runs + 1):
        for manager in (samples if index % 2 == 0 else reversed(samples)):
            result = measure(manager, root, locked, args.build)
            if index:
                print(f"{index} {manager}", *(f"{k}={v:.3f}s" for k, v in result.items()), flush=True)
                samples[manager].append(result)
    for manager, rows in samples.items():
        print(f"median {manager}", *(f"{k}={median(row[k] for row in rows):.3f}s" for k in rows[0]))


if __name__ == "__main__":
    main()
