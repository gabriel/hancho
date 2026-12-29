"""Report the GitHub sources actually selected by SwiftPM, Cargo and mise."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import tomllib
from typing import NamedTuple

LLAMA_URL = "https://github.com/ggml-org/llama.cpp"
RESOLVED = Path("Hancho.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")


def swift_pins():
    return {pin["identity"]: pin for pin in json.loads(RESOLVED.read_text())["pins"]}


def llama_revision():
    return tomllib.loads(Path("mise.toml").read_text())["tools"]["http:llama-cpp"]["version"]


def version_key(version):
    return tuple(map(int, version.split(".")))


def latest_tag(refs):
    tags = {}
    for line in refs.splitlines():
        sha, ref = line.split()
        if match := re.fullmatch(r"refs/tags/v?(\d+\.\d+\.\d+)(\^\{\})?", ref):
            version, peeled = match.groups()
            if peeled or version not in tags:
                tags[version] = sha
    if not tags:
        raise ValueError("No stable GitHub version tags found.")
    version = max(tags, key=version_key)
    return {"version": version, "revision": tags[version]}


def latest(pin, **git_options):
    url = pin["location"]
    if not url.startswith("https://github.com/"):
        raise ValueError(f"Expected a GitHub library, got {url}")
    if "version" in pin["state"]:
        refs = subprocess.check_output(["git", "ls-remote", "--tags", url], text=True, **git_options)
        state = latest_tag(refs)
    else:
        head = subprocess.check_output(
            ["git", "ls-remote", "--exit-code", url, "HEAD"], text=True, **git_options,
        )
        revision, ref = head.split()
        if ref != "HEAD" or not re.fullmatch(r"[0-9a-f]{40}", revision):
            raise ValueError(f"Invalid HEAD for {url}")
        state = {"revision": revision}
    return {"location": url, "state": state}


class Update(NamedTuple):
    label: str
    date: str = ""
    title: str = ""


def upstream_info(url, revision, **git_options):
    # Fetch just the advertised commit, without touching the build's checkouts.
    with tempfile.TemporaryDirectory() as repo:
        subprocess.run(["git", "init", "--bare", "-q", repo], check=True, **git_options)
        subprocess.run(
            ["git", "-C", repo, "fetch", "-q", "--no-tags", "--depth=1", "--filter=tree:0", url, revision],
            check=True, **git_options,
        )
        _, date, title = commit_info(repo, revision, **git_options)
        return date, title


def out_of_date(pin):
    # Reporting is best effort. Beta resolution still requires a successful lookup.
    state = pin["state"]
    options = dict(timeout=5, stderr=subprocess.DEVNULL, env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))
    try:
        remote = latest(pin, **options)["state"]
        if "version" in state:
            version = remote["version"]
            return Update(version if version_key(version) > version_key(state["version"]) else "")
    except (OSError, subprocess.SubprocessError, ValueError):
        return Update("unknown")
    revision = remote["revision"]
    if revision == state["revision"]:
        return Update("")
    try:
        date, title = upstream_info(pin["location"], revision, **options)
        return Update(revision[:12], date, title)
    except (OSError, subprocess.SubprocessError, ValueError):
        return Update(revision[:12])


def commit_info(path, ref, *, env=os.environ, **git_options):
    line = subprocess.check_output(
        ["git", "-C", path, "log", "-1", "--date=short-local", "--format=%H %cd %s", ref],
        env=dict(env, TZ="UTC"), text=True, **git_options,
    ).rstrip("\n")
    commit, date, title = line.split(" ", 2)
    return commit, date, "".join(c for c in title if c.isprintable())


def checkout_info(path, revision):
    commit, date, title = commit_info(path, "HEAD")
    if commit != revision:
        raise SystemExit(f"{path} is at {commit}, expected {revision}")
    return date, title


def check_beta_pin(item):
    name, pin = item
    try:
        current = latest(pin, timeout=15, env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))["state"]
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise SystemExit(f"Cannot verify {name} on GitHub before signing the beta: {error}") from error
    built = pin["state"]
    if current != built:
        print(f"{name} changed during the beta build: built {built}, GitHub has {current}", file=sys.stderr)
        raise SystemExit(os.EX_TEMPFAIL)
    return Update("")


def development_updates(pins, cache):
    # Only cache the advisory GitHub column. Always read and verify local Git
    # revisions, even on a hit. Beta signing has its own live, fail-closed path.
    key = hashlib.sha256(json.dumps(pins, sort_keys=True).encode()).hexdigest()
    path = cache / f"{key}.json"
    if not os.getenv("HANCHO_SWIFTDEPOT_REFRESH") and path.is_file():
        try:
            if 0 <= time.time() - path.stat().st_mtime < 300:
                data = json.loads(path.read_bytes())
                if isinstance(data, dict) and data.keys() == pins.keys() and all(
                    isinstance(row, list) and len(row) == 3 and all(isinstance(v, str) for v in row)
                    for row in data.values()
                ):
                    return {name: Update(*row) for name, row in data.items()}
        except (OSError, ValueError):
            pass
    with ThreadPoolExecutor(max_workers=6) as pool:
        updates = dict(zip(pins, pool.map(out_of_date, pins.values())))
    if all(update.label != "unknown" for update in updates.values()):
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as temp:
            new = Path(temp) / "updates"
            new.write_text(json.dumps(updates))
            new.replace(path)
    return updates


def report(update_cache=None):
    default = Path(os.environ["HANCHO_DERIVED_DATA"]) / "SourcePackages"
    checkouts = Path(os.getenv("HANCHO_SOURCE_PACKAGES", default)) / "checkouts"
    pins = swift_pins()
    local = os.getenv("HANCHO_BETA_LIBRARIES")
    if local:
        pins.update(json.loads((Path(local) / "pins.json").read_text()))
    else:
        pins["llama.cpp"] = {"location": LLAMA_URL, "state": {"revision": llama_revision()}}
    if update_cache and not local:
        updates = development_updates(pins, update_cache)
    else:
        with ThreadPoolExecutor(max_workers=6) as pool:
            if local:
                # This report is written just before signing. Compare full revisions, even for tags.
                updates = dict(zip(pins, pool.map(check_beta_pin, pins.items())))
            else:
                updates = dict(zip(pins, pool.map(out_of_date, pins.values())))
    rows = []
    for name, pin in sorted(pins.items()):
        state = pin["state"]
        revision = state["revision"]
        if local and (Path(local) / name).is_dir():
            date, title = checkout_info(Path(local) / name, revision)
        elif name == "llama.cpp":
            # mise installs an archive without .git.
            sha, date, title = Path("scripts/llama-commit.txt").read_text().strip().split(" ", 2)
            if sha != revision:
                raise SystemExit("Update scripts/llama-commit.txt for the llama.cpp pin.")
        else:
            path = checkouts / pin["location"].removesuffix(".git").split("/")[-1]
            date, title = checkout_info(path, revision)
        update = updates[name]
        prefix = f"{name:26} {state.get('version', '-'):8} {revision[:12]}  "
        rows.append(f"{prefix}{update.label:12}  {date}  {title}")
        if update.date:
            rows.append(" " * len(prefix) + f"{'Latest':12}  {update.date}  {update.title}")
    print(f"{'Library':26} {'Version':8} {'Commit':12}  {'Out of date':12}  Date (UTC)  Commit title")
    print("\n".join(rows))
    crates = tomllib.loads(Path("Cargo.lock").read_text())["package"]
    direct = tomllib.loads(Path("Cargo.toml").read_text())["dependencies"]
    print("Cargo (crates.io)  " + ", ".join(
        f"{p['name']} {p['version']}" for p in crates
        if p["name"] in direct and p.get("source", "").startswith("registry+")
    ))


if __name__ == "__main__":
    report(Path(os.environ["HANCHO_SWIFTDEPOT_CACHE"]) / "updates" if sys.argv[1:] == ["--swiftdepot-debug"] else None)
