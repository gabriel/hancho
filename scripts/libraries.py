"""Report the GitHub sources actually selected by SwiftPM, Cargo and mise."""

import json
import os
from pathlib import Path
import subprocess
import tomllib

RESOLVED = Path("Hancho.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")


def swift_pins():
    return {pin["identity"]: pin for pin in json.loads(RESOLVED.read_text())["pins"]}


def llama_revision():
    return tomllib.loads(Path("mise.toml").read_text())["tools"]["http:llama-cpp"]["version"]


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
        pins["llama.cpp"] = {"state": {"revision": llama_revision()}}
    rows = []
    for name, pin in sorted(pins.items()):
        state = pin["state"]
        revision = state["revision"]
        if local and (Path(local) / name).is_dir():
            date, title = checkout_info(Path(local) / name, revision)
        elif name == "llama.cpp":
            # mise installs an archive without .git. Keep ordinary builds offline.
            sha, date, title = Path("scripts/llama-commit.txt").read_text().strip().split(" ", 2)
            if sha != revision:
                raise SystemExit("Update scripts/llama-commit.txt for the llama.cpp pin.")
        else:
            path = checkouts / pin["location"].removesuffix(".git").split("/")[-1]
            date, title = checkout_info(path, revision)
        rows.append(f"{name:26} {state.get('version', '-'):8} {revision[:12]}  {date}  {title}")
    print(f"{'Library':26} {'Version':8} {'Commit':12}  {'Date (UTC)':10}  Commit title")
    print("\n".join(rows))
    crates = tomllib.loads(Path("Cargo.lock").read_text())["package"]
    direct = tomllib.loads(Path("Cargo.toml").read_text())["dependencies"]
    print("Cargo (crates.io)  " + ", ".join(
        f"{p['name']} {p['version']}" for p in crates
        if p["name"] in direct and p.get("source", "").startswith("registry+")
    ))


if __name__ == "__main__":
    report()
