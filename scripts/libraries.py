"""Report the GitHub sources actually selected by SwiftPM, Cargo and mise."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import tomllib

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


def out_of_date(pin):
    # Reporting is best effort. Beta resolution still requires a successful lookup.
    state = pin["state"]
    try:
        remote = latest(pin, timeout=5, stderr=subprocess.DEVNULL,
                        env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))["state"]
        if "version" in state:
            version = remote["version"]
            return version if version_key(version) > version_key(state["version"]) else ""
        return remote["revision"][:12] if remote["revision"] != state["revision"] else ""
    except (OSError, subprocess.SubprocessError, ValueError):
        return "unknown"


def checkout_info(path, revision):
    line = subprocess.check_output(
        ["git", "-C", path, "log", "-1", "--date=short-local", "--format=%H %cd %s"],
        env=dict(os.environ, TZ="UTC"), text=True,
    ).rstrip("\n")
    commit, date, title = line.split(" ", 2)
    if commit != revision:
        raise SystemExit(f"{path} is at {commit}, expected {revision}")
    return date, "".join(c for c in title if c.isprintable())


def report():
    checkouts = Path(os.environ["HANCHO_DERIVED_DATA"]) / "SourcePackages/checkouts"
    pins = swift_pins()
    local = os.getenv("HANCHO_BETA_LIBRARIES")
    if local:
        pins.update(json.loads((Path(local) / "pins.json").read_text()))
    else:
        pins["llama.cpp"] = {"location": LLAMA_URL, "state": {"revision": llama_revision()}}
    with ThreadPoolExecutor(max_workers=6) as pool:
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
        rows.append(f"{name:26} {state.get('version', '-'):8} {revision[:12]}  {updates[name]:12}  {date}  {title}")
    print(f"{'Library':26} {'Version':8} {'Commit':12}  {'Out of date':12}  Date (UTC)  Commit title")
    print("\n".join(rows))
    crates = tomllib.loads(Path("Cargo.lock").read_text())["package"]
    direct = tomllib.loads(Path("Cargo.toml").read_text())["dependencies"]
    print("Cargo (crates.io)  " + ", ".join(
        f"{p['name']} {p['version']}" for p in crates
        if p["name"] in direct and p.get("source", "").startswith("registry+")
    ))


if __name__ == "__main__":
    report()
