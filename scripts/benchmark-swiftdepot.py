"""Compare SwiftDepot and Xcode for Hancho in disposable workspaces with warm caches."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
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


def verify(packages, locked, lockfile=RESOLVED):
    if lockfile.read_bytes() != locked:
        raise RuntimeError("Package.resolved changed during benchmark")
    for pin in json.loads(locked)["pins"]:
        repo = pin["location"].removesuffix(".git").split("/")[-1]
        directory = packages / "checkouts" / repo
        revision = subprocess.check_output(["git", "-C", directory, "rev-parse", "HEAD"], text=True)
        if revision.strip() != pin["state"]["revision"] or not (directory / "Package.swift").is_file():
            raise RuntimeError(f"Invalid checkout for {repo}")
    if not (packages / "artifacts/sparkle/Sparkle/Sparkle.xcframework/Info.plist").is_file():
        raise RuntimeError("Missing Sparkle binary artifact")


def measure(manager, root, locked, build, warm):
    with tempfile.TemporaryDirectory(dir=root) as directory:
        derived = Path(directory)
        xcode = [
            "xcodebuild", "-project", "Hancho.xcodeproj", "-scheme", "Hancho",
            "-configuration", "Debug", "-destination", f"platform=macOS,arch={platform.machine()}",
            "-derivedDataPath", derived, "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
        ]
        if manager != "swiftdepot":
            restore, _ = timed([*xcode, "-resolvePackageDependencies"])
            packages = derived / "SourcePackages"
        else:
            restore, path = timed([
                "scripts/swiftdepot.sh", "--scratch", derived / "Packages",
                *(["--offline"] if warm else []), "xcode", "Hancho.xcodeproj", "--scheme", "Hancho",
            ])
            packages = Path(path.strip())
            xcode.extend(["-clonedSourcePackagesDirPath", packages])
        verify(packages, locked)
        result = {"restore": restore}
        if build:
            if manager != "xcode":
                # Independent caches, each primed once. The control isolates
                # Xcode's compilation caching from the cost of installation.
                xcode.extend(["COMPILATION_CACHE_ENABLE_CACHING=YES",
                              f"COMPILATION_CACHE_CAS_PATH={root}/{manager}.noindex"])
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
                print(" ", manager, metrics[0], flush=True)
        return result


@contextmanager
def signed_checkout():
    """Keep the developer's sources, app and mutable build directories untouched."""
    with tempfile.TemporaryDirectory(dir=Path.cwd().parent, prefix="hancho-bench-") as parent:
        path = Path(parent) / "checkout"
        subprocess.run(["git", "worktree", "add", "--quiet", "--detach", path, "HEAD"], check=True)
        try:
            yield path
        finally:
            subprocess.run(["git", "worktree", "remove", path], check=True)


def profiled_build(checkout, manager, env):
    task = "build-xcode" if manager == "xcode" else "build"
    start = time.perf_counter()
    phases = [("startup", start)]
    log = []
    with subprocess.Popen(["mise", task], cwd=checkout, env=env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as process:
        for line in process.stdout:
            log.append(line)
            if line.startswith("hancho-profile "):
                phases.append((line.split()[1], time.perf_counter()))
    end = time.perf_counter()
    if process.returncode:
        print("".join(log), file=sys.stderr)
        raise RuntimeError(f"mise {task} failed with exit code {process.returncode}")
    times = {}
    for (name, begin), (_, finish) in zip(phases, phases[1:] + [("end", end)]):
        times[name] = times.get(name, 0) + finish - begin
    if not {"stage", "libraries", "sign", "verify", "publish"}.issubset(times):
        raise RuntimeError("Missing signed build phases")
    if ("restore" in times) != (manager != "xcode"):
        raise RuntimeError(f"Unexpected package manager for {manager}: {times}")
    return end - start, times


def signed_samples(manager, checkout, storage, locked, warm):
    env = dict(os.environ, HANCHO_BUILD_ROOT=str(storage), HANCHO_BUILD_PROFILE="1",
               HANCHO_CODE_SIGN_IDENTITY="-")
    for var in ("HANCHO_BUILD_ACTIVE", "HANCHO_DERIVED_DATA", "HANCHO_SOURCE_PACKAGES", "CARGO_TARGET_DIR",
                "HANCHO_SWIFT_PM", "HANCHO_BETA_LIBRARIES", "HANCHO_SWIFTDEPOT_BUILD", "CONFIGURATION"):
        env.pop(var, None)
    if manager == "swiftdepot+xcode":
        env["HANCHO_SWIFTDEPOT_BUILD"] = "xcode"

    source = checkout / "Sources/Hancho/HanchoApp.swift"
    original = source.read_bytes()
    anchor = b'Window("Hancho", id: "main")'
    if original.count(anchor) != 1:
        raise RuntimeError("Update the Swift edit fixture for this checkout")
    app = checkout / "dist/Hancho.app"
    binary = app / "Contents/MacOS/Hancho"
    worktree = hashlib.sha256(bytes(checkout.resolve())).hexdigest()[:16]
    root = storage / "worktrees" / worktree
    results = {}
    try:
        for phase in (["fresh", "repeat", "edit1", "edit2"] if warm else ["fresh"]):
            marker = f"Hancho SwiftDepot benchmark {phase}".encode() if phase.startswith("edit") else None
            if marker:
                source.write_bytes(original.replace(anchor, anchor.replace(b"Hancho", marker)))
            duration, times = profiled_build(checkout, manager, env)
            if warm and manager == "swiftdepot":
                required = "reuse" if phase == "repeat" else "swiftc"
                if required not in times or "xcode" in times or (phase == "repeat" and "swiftc" in times):
                    raise RuntimeError(f"Unexpected SwiftDepot build path for {phase}: {times}")
            elif manager != "swiftdepot" and "xcode" not in times:
                raise RuntimeError("Expected Xcode build")
            if not os.access(binary, os.X_OK) or (marker and marker not in binary.read_bytes()):
                raise RuntimeError(f"Missing or stale executable for {phase}")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            if (info["CFBundleIdentifier"] != "dev.fritz.Hancho.debug" or "SUFeedURL" in info
                    or info["HanchoDataIdentifier"] != f"dev.fritz.Hancho.debug.{worktree[:8]}"):
                raise RuntimeError("Unexpected Debug app identity or feed")
            if manager == "xcode":
                packages = root / "DerivedData/SourcePackages"
            else:
                (state,) = (root / "DerivedData-swiftdepot/Packages").glob("*/workspace-state.json")
                packages = state.parent
            verify(packages, locked, checkout / RESOLVED)
            report = (app / "Contents/Resources/Libraries.txt").read_text()
            if any(pin["state"]["revision"][:12] not in report for pin in json.loads(locked)["pins"]):
                raise RuntimeError("Missing library revision")
            if not (app / "Contents/Resources/Licenses/Sparkle.txt").is_file():
                raise RuntimeError("Missing Sparkle license")
            print(f"  {phase} {duration:.3f}s", *(f"{k}={v:.3f}" for k, v in times.items()), flush=True)
            results[phase] = duration
    finally:
        source.write_bytes(original)
    return results


def benchmark_signed(parent, runs, locked):
    print("Signed Debug builds at HEAD. Fresh build directories, repeat and two real Swift edits.", flush=True)
    subprocess.run(["git", "log", "-1", "--oneline"], check=True)
    order = ["xcode", "swiftdepot+xcode", "swiftdepot"]
    samples = {manager: [] for manager in order}
    for index in range(runs + 1):
        with signed_checkout() as checkout:
            if (checkout / RESOLVED).read_bytes() != locked:
                raise RuntimeError("Commit Package.resolved before benchmarking HEAD")
            for manager in order:
                with tempfile.TemporaryDirectory(dir=parent) as storage:
                    print(f"{index or 'warmup'} {manager}", flush=True)
                    row = signed_samples(manager, checkout, Path(storage), locked, warm=index > 0)
                    if index:
                        samples[manager].append(row)
        order = order[1:] + order[:1]
    for manager, rows in samples.items():
        print(f"median {manager}", *(f"{k}={median(row[k] for row in rows):.3f}s" for k in rows[0]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--signed", action="store_true", help="Profile signed builds in temporary Git worktrees at HEAD")
    mode.add_argument("--build", action="store_true", help="Also time unsigned Debug builds")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    locked = RESOLVED.read_bytes()
    parent = Path(os.environ["HANCHO_DERIVED_DATA"]).parent
    if args.signed:
        return benchmark_signed(parent, args.runs, locked)
    order = ["xcode", "xcode+cache", "swiftdepot"] if args.build else ["xcode", "swiftdepot"]
    samples = {manager: [] for manager in order}
    subprocess.run(["xcodebuild", "-version"], check=True)
    print("Priming caches. Each sample gets new package and DerivedData directories.", flush=True)
    with tempfile.TemporaryDirectory(dir=parent) as root:
        for index in range(args.runs + 1):
            for manager in order:
                result = measure(manager, root, locked, args.build, warm=index > 0)
                if index:
                    print(f"{index} {manager}", *(f"{k}={v:.3f}s" for k, v in result.items()), flush=True)
                    samples[manager].append(result)
            order = order[1:] + order[:1]
    for manager, rows in samples.items():
        print(f"median {manager}", *(f"{k}={median(row[k] for row in rows):.3f}s" for k in rows[0]))


if __name__ == "__main__":
    main()
