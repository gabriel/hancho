"""Exercise beta resolution and build reports without contacting GitHub."""

from contextlib import chdir, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

import beta
import libraries


class LibraryTests(unittest.TestCase):
    def test_latest_stable_version_uses_numeric_order_and_peeled_commit(self):
        refs = """aaa refs/tags/1.9.0
bbb refs/tags/v1.10.0
ccc refs/tags/v1.10.0^{}
ddd refs/tags/2.0.0-beta.1"""
        self.assertEqual(beta.latest_tag(refs), {"version": "1.10.0", "revision": "ccc"})
        with self.assertRaises(SystemExit):
            beta.latest_tag("ddd refs/tags/2.0.0-beta.1")

    def test_revision_tracks_default_branch_and_never_falls_back(self):
        pin = {"location": "https://github.com/gabriel/model-catalog.git", "state": {"revision": "old"}}
        with patch("subprocess.check_output", return_value="new\tHEAD\n") as remote:
            _, updated = beta.refresh(("model-catalog", pin))
            self.assertEqual(updated["state"], {"revision": "new"})
            self.assertEqual(remote.call_args.args[0][-1], "HEAD")
            remote.side_effect = subprocess.CalledProcessError(1, "git")
            with self.assertRaises(subprocess.CalledProcessError):
                beta.refresh(("model-catalog", pin))

    def test_scratch_manifests_and_lockfiles_agree(self):
        root = Path.cwd()
        pins = libraries.swift_pins()
        pins["llama.cpp"] = {"location": "https://github.com/ggml-org/llama.cpp", "state": {"revision": "new"}}
        pins["swift-settings-ui"]["state"]["version"] = "1.2.3"
        model = pins["model-catalog"]
        model["state"]["revision"] = "a" * 40
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            for name in ("Cargo.toml", "project.yml"):
                shutil.copyfile(root / name, name)
            for name in ("swift-component-catalog", "fritz"):
                local = Path("Libraries") / name
                local.mkdir(parents=True)
                (local / "Package.swift").write_text(
                    f'.package(url: "{model["location"]}", revision: "old")\n'
                    '.package(url: "https://github.com/gabriel/swift-settings-ui.git", exact: "0.1.0")'
                )
            workspace = Path("Libraries/fritz/Cargo.toml")
            workspace.write_text(
                f'model-catalog = {{ git = "{model["location"]}", rev = "abc" }}'
            )
            beta.configure(pins)
            self.assertIn("exactVersion: 1.2.3", Path("project.yml").read_text())
            self.assertIn("path: Libraries/fritz", Path("project.yml").read_text())
            cargo = tomllib.loads(Path("Cargo.toml").read_text())
            self.assertEqual(cargo["dependencies"]["fritz-gguf"]["path"], "Libraries/fritz/native")
            rev = model["state"]["revision"]
            self.assertIn(rev, workspace.read_text())
            for manifest in Path("Libraries").glob("*/Package.swift"):
                self.assertIn(rev, manifest.read_text())
                self.assertIn('exact: "1.2.3"', manifest.read_text())

            libraries.RESOLVED.parent.mkdir(parents=True)
            remote = [dict(pin, identity=name) for name, pin in pins.items() if name not in beta.LOCAL]
            libraries.RESOLVED.write_text(json.dumps({"pins": remote}))
            lock = Path("Cargo.lock")
            lock.write_text(f'[[package]]\nname = "model-catalog"\nsource = "git+{model["location"]}?rev={rev}#{rev}"')
            beta.verify(pins)
            lock.write_text(lock.read_text().replace(rev, "old"))
            with self.assertRaisesRegex(SystemExit, "Cargo"):
                beta.verify(pins)
            pins["sparkle"]["state"]["revision"] = "different"
            with self.assertRaisesRegex(SystemExit, "sparkle"):
                beta.verify(pins)

    def test_report_matches_checked_out_commits_and_archive(self):
        output = StringIO()
        with patch.dict(os.environ, HANCHO_DERIVED_DATA="/example"), redirect_stdout(output):
            with patch("subprocess.check_output", return_value="abc 2026-12-28 Title\n"):
                with self.assertRaisesRegex(SystemExit, "expected"):
                    libraries.checkout_info(Path("repo"), "def")
            with patch("libraries.checkout_info", return_value=("2026-12-28", "Commit subject")):
                libraries.report()
        self.assertIn("2026-12-28  Commit subject", output.getvalue())
        self.assertIn(libraries.llama_revision()[:12], output.getvalue())
        self.assertIn("swift-component-catalog", output.getvalue())
        self.assertIn("tokio ", output.getvalue())

    def test_release_ends_with_the_matching_app_report(self):
        wrapper = Path("scripts/release.sh").resolve()
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            tool = Path("macos-release")
            tool.write_text('#!/bin/bash\necho "$@"\n')
            tool.chmod(0o755)
            env = dict(os.environ, MACOS_RELEASE_ROOT=tmp)
            for args, folder, report in (
                (["beta"], "dist", "new"),
                (["beta", "0.1.0-beta.2", "3"], "dist/releases/0.1.0-beta.2/work", "resumed"),
            ):
                resources = Path(folder) / "Hancho.app/Contents/Resources"
                resources.mkdir(parents=True)
                (resources / "Libraries.txt").write_text(report)
                output = subprocess.check_output([wrapper, *args], text=True, env=env)
                self.assertEqual(output, " ".join(args) + "\n" + report)
