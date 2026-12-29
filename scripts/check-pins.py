"""Verify shared CI and CLI pins, Swift components and Swift/Rust dependencies."""
import json
from pathlib import Path
import re
import subprocess
import tomllib

tools = tomllib.loads(Path("mise.toml").read_text())["tools"]
swiftdepot = tools["github:gabriel/swift-depot"]
version = swiftdepot["version"]
if (not re.fullmatch(r"\d+\.\d+\.\d+", version)
        or not re.fullmatch("sha256:[a-f0-9]{64}", swiftdepot.get("checksum", ""))):
    raise SystemExit("Pin SwiftDepot to a release version and its archive SHA-256.")
if subprocess.check_output(["swiftdepot", "--version"], text=True).strip() != f"swiftdepot {version}":
    raise SystemExit(f"Run mise install to use SwiftDepot {version}.")
print(f"Using SwiftDepot {version} from mise")

release = tools["http:macos-release"]["version"]
workflow = "gabriel/macos-release/.github/workflows/runner-ci.yml"
if (not re.fullmatch("[a-f0-9]{40}", release)
        or f"    uses: {workflow}@{release}" not in Path(".github/workflows/ci.yml").read_text().splitlines()):
    raise SystemExit("Pin the macos-release CLI and reusable workflow to the same full commit.")
print(f"Mac mini workflow and CLI agree on macos-release {release}")

project = Path("Hancho.xcodeproj")
swift = json.loads((project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved").read_text())["pins"]
rust = tomllib.loads(Path("Cargo.lock").read_text())["package"]
fritz = tomllib.loads(Path("Cargo.toml").read_text())["dependencies"]["fritz-gguf"]["rev"]

specification = Path("project.yml").read_text()
generated = (project / "project.pbxproj").read_text()


def swift_pin(repo):
    url = f"https://github.com/gabriel/{repo}.git"
    revisions = [pin["state"]["revision"] for pin in swift if pin["identity"] == repo and pin["location"] == url]
    if len(revisions) != 1 or not re.fullmatch("[a-f0-9]{40}", revisions[0]):
        raise SystemExit(f"Missing or ambiguous Swift revision for {repo}.")
    revision = revisions[0]
    if repo != "model-catalog" and (
        f"url: {url}\n    revision: {revision}" not in specification
        or f"revision = {revision};" not in generated
    ):
        raise SystemExit(f"Update {repo} in project.yml and regenerate Hancho.xcodeproj.")
    return revision


components = swift_pin("swift-component-catalog")
print(f"Xcode and the Swift lockfile agree on swift-component-catalog {components}")

for repo, crate in (("fritz", "fritz-gguf"), ("model-catalog", "model-catalog")):
    url = f"https://github.com/gabriel/{repo}.git"
    revision = swift_pin(repo)
    sources = [p.get("source") for p in rust if p["name"] == crate]
    if sources != [f"git+{url}?rev={revision}#{revision}"] or (repo == "fritz" and revision != fritz):
        raise SystemExit(f"Resolve the same {repo} commit in the Swift and Cargo lockfiles.")
    print(f"Swift and Rust agree on {repo} {revision}")
