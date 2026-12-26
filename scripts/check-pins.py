"""Verify shared workflow, CLI, Swift and Rust dependency pins."""
import json
from pathlib import Path
import re
import tomllib

release = tomllib.loads(Path("mise.toml").read_text())["tools"]["http:macos-release"]["version"]
workflow = "gabriel/macos-release/.github/workflows/runner-ci.yml"
if (not re.fullmatch("[a-f0-9]{40}", release)
        or f"    uses: {workflow}@{release}" not in Path(".github/workflows/ci.yml").read_text().splitlines()):
    raise SystemExit("Pin the macos-release CLI and reusable workflow to the same full commit.")
print(f"Mac mini workflow and CLI agree on macos-release {release}")

project = Path("Hancho.xcodeproj")
swift = json.loads((project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved").read_text())["pins"]
rust = tomllib.loads(Path("Cargo.lock").read_text())["package"]
fritz = tomllib.loads(Path("Cargo.toml").read_text())["dependencies"]["fritz-gguf"]["rev"]

if (not re.fullmatch("[a-f0-9]{40}", fritz)
        or f"    revision: {fritz}" not in Path("project.yml").read_text().splitlines()
        or f"revision = {fritz};" not in (project / "project.pbxproj").read_text()):
    raise SystemExit("Update the Fritz revision in both manifests and regenerate Hancho.xcodeproj.")

for repo, crate in (("fritz", "fritz-gguf"), ("model-catalog", "model-catalog")):
    url = f"https://github.com/gabriel/{repo}.git"
    revisions = [pin["state"]["revision"] for pin in swift if pin["identity"] == repo and pin["location"] == url]
    if len(revisions) != 1 or not re.fullmatch("[a-f0-9]{40}", revisions[0]):
        raise SystemExit(f"Missing or ambiguous Swift revision for {repo}.")
    revision = revisions[0]
    sources = [p.get("source") for p in rust if p["name"] == crate]
    if sources != [f"git+{url}?rev={revision}#{revision}"] or (repo == "fritz" and revision != fritz):
        raise SystemExit(f"Resolve the same {repo} commit in the Swift and Cargo lockfiles.")
    print(f"Swift and Rust agree on {repo} {revision}")
