"""Resolve a fresh beta graph outside the reviewed checkout, then build it locked."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

from libraries import RESOLVED, swift_pins

LOCAL = {"fritz", "swift-component-catalog", "llama.cpp"}


def latest_tag(refs):
    tags = {}
    for line in refs.splitlines():
        sha, ref = line.split()
        if match := re.fullmatch(r"refs/tags/v?(\d+\.\d+\.\d+)(\^\{\})?", ref):
            version, peeled = match.groups()
            if peeled or version not in tags:
                tags[version] = sha
    if not tags:
        raise SystemExit("No stable GitHub version tags found.")
    version = max(tags, key=lambda v: tuple(map(int, v.split("."))))
    return {"version": version, "revision": tags[version]}


def latest(pin):
    url = pin["location"]
    if not url.startswith("https://github.com/"):
        raise SystemExit(f"Expected a GitHub library, got {url}")
    if "version" in pin["state"]:
        refs = subprocess.check_output(["git", "ls-remote", "--tags", url], text=True)
        state = latest_tag(refs)
    else:
        head = subprocess.check_output(["git", "ls-remote", "--exit-code", url, "HEAD"], text=True)
        state = {"revision": head.split()[0]}
    return {"location": url, "state": state}


def refresh(item):
    name, old = item
    pin = latest(old)
    if name in LOCAL:
        repo = Path("Libraries") / name
        revision = pin["state"]["revision"]
        subprocess.run(["git", "init", "-q", repo], check=True)
        subprocess.run(["git", "-C", repo, "fetch", "-q", "--depth=1", pin["location"], revision], check=True)
        subprocess.run(["git", "-C", repo, "checkout", "-q", "--detach", revision], check=True)
    return name, pin


def replace(path, pattern, replacement):
    content, count = re.subn(pattern, replacement, path.read_text())
    if count != 1:
        raise SystemExit(f"Expected one match in {path} for {pattern}")
    path.write_text(content)


def configure(pins):
    # Fritz and the component catalog themselves pin shared dependencies.
    # Redirect both package managers to the same snapshots in this scratch tree.
    project = Path("project.yml")
    for package, name in (("Fritz", "fritz"), ("SwiftComponentCatalog", "swift-component-catalog")):
        replace(project, f"  {package}:\n    url: .*\n    revision: .*",
                f"  {package}:\n    path: Libraries/{name}")
    settings = pins["swift-settings-ui"]["state"]["version"]
    replace(project, r"(  SwiftSettingsUI:\n    url: .*\n    exactVersion: ).*", rf"\g<1>{settings}")
    fritz = Path("Libraries/fritz")
    components = Path("Libraries/swift-component-catalog")
    for path in (fritz / "Package.swift", components / "Package.swift"):
        manifest = path.read_text()
        for name, pin in pins.items():
            state = pin["state"]
            if name == "swift-component-catalog":
                dep = '.package(path: "../swift-component-catalog")'
            else:
                requirement = f'exact: "{state["version"]}"' if "version" in state else f'revision: "{state["revision"]}"'
                dep = f'.package(url: "{pin["location"]}", {requirement})'
            pattern = r'\.package\(url: "' + re.escape(pin["location"]) + r'", [^)]+\)'
            manifest = re.sub(pattern, dep, manifest)
        path.write_text(manifest)
    replace(Path("Cargo.toml"), r'fritz-gguf = \{ git = "[^"]+", rev = "[^"]+"',
            'fritz-gguf = { path = "Libraries/fritz/native"')
    replace(fritz / "Cargo.toml", r'(model-catalog = \{ git = "[^"]+", rev = ")[a-f0-9]+',
            r'\g<1>' + pins["model-catalog"]["state"]["revision"])
    Path("Libraries/pins.json").write_text(json.dumps({name: pins[name] for name in sorted(LOCAL)}, indent=2))


def verify(pins):
    expected = {name: pin for name, pin in pins.items() if name not in LOCAL}
    resolved = swift_pins()
    if LOCAL.intersection(resolved):
        raise SystemExit("Swift resolved a second copy of a local library.")
    # SwiftPM also resolves test-only dependencies of local packages.
    for name in resolved.keys() - expected.keys():
        expected[name] = latest(resolved[name])
    for name, pin in expected.items():
        actual = resolved.get(name, {})
        if any(actual.get(key) != pin[key] for key in ("state", "location")):
            raise SystemExit(f"{name}: GitHub has {pin}, Swift resolved {actual}")
    model = pins["model-catalog"]
    rev = model["state"]["revision"]
    rust = tomllib.loads(Path("Cargo.lock").read_text())["package"]
    git = [(p["name"], p["source"]) for p in rust if p.get("source", "").startswith("git+")]
    if git != [("model-catalog", f'git+{model["location"]}?rev={rev}#{rev}')]:
        raise SystemExit(f"Unexpected Cargo Git revisions: {git}")


def build(distribution):
    root = Path.cwd()
    pins = swift_pins()
    pins["llama.cpp"] = {"location": "https://github.com/ggml-org/llama.cpp", "state": {}}
    (root / "dist").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root / "dist", prefix="beta-") as tmp, chdir(tmp):
        for name in ("Sources", "Tests", "Resources", "scripts", "native"):
            shutil.copytree(root / name, name)
        for name in ("Cargo.toml", "project.yml", "LICENSE", "release.toml"):
            shutil.copyfile(root / name, name)
        print("Resolving the latest beta libraries from GitHub...", flush=True)
        with ThreadPoolExecutor(max_workers=6) as pool:
            pins = dict(pool.map(refresh, pins.items()))
        configure(pins)
        env = dict(os.environ, CONFIGURATION="release", HANCHO_BUILD_ACTIVE=tmp,
                   HANCHO_BETA_LIBRARIES=f"{tmp}/Libraries",
                   HANCHO_DERIVED_DATA=f"{tmp}/DerivedData", CARGO_TARGET_DIR=f"{tmp}/Cargo")
        subprocess.run(["xcodegen", "generate"], env=env, check=True)
        subprocess.run(["scripts/build-app.sh", "--resolve"], env=env, check=True)
        verify(pins)
        subprocess.run(["scripts/build-app.sh"] + (["--distribution"] if distribution else []),
                       env=env, check=True)
        if distribution:
            work = root / "dist/releases" / env["HANCHO_VERSION"] / "work"
            for path in (RESOLVED, Path("Cargo.lock"), Path("Libraries/pins.json")):
                shutil.copyfile(path, work / path.name)
        app = root / "dist/Hancho.app"
        if app.exists():
            app.rename("previous.app")
        Path("dist/Hancho.app").rename(app)
        print(f"Built {app}")
        if not distribution:
            print((app / "Contents/Resources/Libraries.txt").read_text(), end="")


if __name__ == "__main__":
    if sys.argv[1:] == ["--distribution"] and os.environ["HANCHO_CHANNEL"] != "beta":
        os.execv("scripts/build-app.sh", ["scripts/build-app.sh", "--distribution"])
    build(sys.argv[1:] == ["--distribution"])
