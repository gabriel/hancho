"""Exercise beta resolution and build reports without contacting GitHub."""

from contextlib import chdir, redirect_stderr, redirect_stdout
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
    def test_swiftdepot_advisory_cache_tracks_pins_expires_and_can_be_refreshed(self):
        pin = {"state": {"revision": "a" * 40}}
        with tempfile.TemporaryDirectory() as tmp, patch("libraries.out_of_date") as query, patch.dict(os.environ):
            os.environ.pop("HANCHO_SWIFTDEPOT_REFRESH", None)
            cache = Path(tmp)
            query.return_value = libraries.Update("newer", "2026-12-28", "Update")
            pins = {"kit": pin}
            first = libraries.development_updates(pins, cache)
            self.assertEqual(libraries.development_updates(pins, cache), first)
            self.assertEqual(query.call_count, 1)
            path, = cache.glob("*.json")
            os.utime(path, (0, 0))
            libraries.development_updates(pins, cache)
            path.write_text("incomplete")
            libraries.development_updates(pins, cache)
            pin["state"]["revision"] = "b" * 40
            libraries.development_updates(pins, cache)
            os.environ["HANCHO_SWIFTDEPOT_REFRESH"] = "1"
            libraries.development_updates(pins, cache)
            self.assertEqual(query.call_count, 5)

    def test_failed_swiftdepot_update_lookup_is_retried(self):
        with tempfile.TemporaryDirectory() as tmp, patch("libraries.out_of_date") as query:
            query.side_effect = [libraries.Update("unknown"), libraries.Update("")]
            for label in ("unknown", ""):
                updates = libraries.development_updates({"kit": {}}, Path(tmp))
                self.assertEqual(updates["kit"].label, label)

    def test_latest_stable_version_uses_numeric_order_and_peeled_commit(self):
        refs = """aaa refs/tags/1.9.0
bbb refs/tags/v1.10.0
ccc refs/tags/v1.10.0^{}
ddd refs/tags/2.0.0-beta.1"""
        self.assertEqual(libraries.latest_tag(refs), {"version": "1.10.0", "revision": "ccc"})
        with self.assertRaises(ValueError):
            libraries.latest_tag("ddd refs/tags/2.0.0-beta.1")

    def test_revision_tracks_default_branch_and_never_falls_back(self):
        pin = {"location": "https://github.com/gabriel/model-catalog.git", "state": {"revision": "old"}}
        with patch("subprocess.check_output", return_value="a" * 40 + "\tHEAD\n") as remote:
            _, updated = beta.refresh(("model-catalog", pin))
            self.assertEqual(updated["state"], {"revision": "a" * 40})
            self.assertEqual(remote.call_args.args[0][-1], "HEAD")
            with patch("libraries.upstream_info", return_value=("2026-12-29", "Improved catalog")) as info:
                self.assertEqual(libraries.out_of_date(updated), libraries.Update(""))
                info.assert_not_called()
                expected = libraries.Update("a" * 12, "2026-12-29", "Improved catalog")
                self.assertEqual(libraries.out_of_date(pin), expected)
                self.assertEqual(info.call_args.args, (pin["location"], "a" * 40))
                info.side_effect = subprocess.TimeoutExpired("git", 5)
                self.assertEqual(libraries.out_of_date(pin), libraries.Update("a" * 12))
            remote.side_effect = subprocess.CalledProcessError(1, "git")
            with self.assertRaises(subprocess.CalledProcessError):
                beta.refresh(("model-catalog", pin))

    def test_upstream_info_uses_advertised_commit_and_utc_date(self):
        with tempfile.TemporaryDirectory() as repo:
            git = ["git", "-C", repo]
            subprocess.run([*git, "init", "-q"], check=True)
            subprocess.run([*git, "config", "uploadpack.allowFilter", "true"], check=True)
            commit = [*git, "-c", "user.name=Test", "-c", "user.email=test@example.org",
                      "commit", "-q", "--allow-empty", "--no-gpg-sign", "-m"]
            env = dict(os.environ, GIT_COMMITTER_DATE="2026-12-28T22:00:00-08:00")
            subprocess.run([*commit, "Advertised title\n\nBody"], env=env, check=True)
            revision = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
            subprocess.run([*commit, "Later commit"], env=env, check=True)
            info = libraries.upstream_info(Path(repo).as_uri(), revision)
            self.assertEqual(info, ("2026-12-29", "Advertised title"))

    def test_version_updates_only_show_newer_stable_tags(self):
        pin = {"location": "https://github.com/example/lib", "state": {"version": "1.9.0", "revision": "old"}}
        refs = "aaa refs/tags/v1.10.0\nbbb refs/tags/2.0.0-beta.1"
        with patch("subprocess.check_output", return_value=refs) as remote:
            self.assertEqual(libraries.out_of_date(pin).label, "1.10.0")
            self.assertIn("--tags", remote.call_args.args[0])
            pin["state"]["version"] = "1.10.0"
            self.assertEqual(libraries.out_of_date(pin).label, "")
            pin["state"]["version"] = "1.11.0"
            self.assertEqual(libraries.out_of_date(pin).label, "")

    def test_report_lookup_failures_are_nonfatal(self):
        pin = {"location": libraries.LLAMA_URL, "state": {"revision": "old"}}
        with patch("subprocess.check_output", side_effect=subprocess.TimeoutExpired("git", 5)) as remote:
            self.assertEqual(libraries.out_of_date(pin).label, "unknown")
            self.assertEqual(remote.call_args.kwargs["timeout"], 5)
            self.assertEqual(remote.call_args.kwargs["env"]["GIT_TERMINAL_PROMPT"], "0")
            remote.side_effect = subprocess.CalledProcessError(1, "git")
            self.assertEqual(libraries.out_of_date(pin).label, "unknown")
        with patch("subprocess.check_output", return_value=""):
            self.assertEqual(libraries.out_of_date(pin).label, "unknown")
            pin["state"]["version"] = "1.0.0"
            self.assertEqual(libraries.out_of_date(pin).label, "unknown")

    def test_beta_report_rechecks_local_and_resolved_revisions_before_signing(self):
        local = {"location": libraries.LLAMA_URL, "state": {"revision": "a" * 40}}
        tagged = {"location": "https://github.com/example/lib", "state": {"version": "1.0.0", "revision": "b" * 40}}
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.dict(os.environ, HANCHO_DERIVED_DATA=tmp, HANCHO_BETA_LIBRARIES=tmp),
            patch("libraries.swift_pins", side_effect=lambda: {"lib": tagged}),
            patch("libraries.checkout_info", return_value=("2026-12-28", "Title")),
            patch("libraries.latest") as latest,
            redirect_stdout(StringIO()) as output,
            redirect_stderr(StringIO()) as errors,
        ):
            (Path(tmp) / "llama.cpp").mkdir()
            (Path(tmp) / "pins.json").write_text(json.dumps({"llama.cpp": local}))
            latest.side_effect = lambda pin, **options: pin
            libraries.report()
            self.assertIn("llama.cpp", output.getvalue())
            self.assertEqual(latest.call_count, 2)

            for name, target in (("llama.cpp", local), ("lib", tagged)):
                # A tag can move without changing its version or the short commit prefix.
                def changed(pin, **options):
                    if pin != target:
                        return pin
                    state = pin["state"]
                    return {"state": dict(state, revision=state["revision"][:-1] + "c")}

                latest.side_effect = changed
                with self.assertRaises(SystemExit) as stopped:
                    libraries.report()
                self.assertEqual(stopped.exception.code, os.EX_TEMPFAIL)
                self.assertIn(f"{name} changed", errors.getvalue())

            latest.side_effect = subprocess.TimeoutExpired("git", 15)
            with self.assertRaisesRegex(SystemExit, "Cannot verify"):
                libraries.report()

    def test_beta_rebuilds_once_if_libraries_move(self):
        with patch("beta.build_once", side_effect=[False, True]) as attempt, redirect_stdout(StringIO()):
            beta.build(distribution=True)
            self.assertEqual(attempt.call_count, 2)
            self.assertTrue(all(call.args == (True,) for call in attempt.call_args_list))
        with patch("beta.build_once", return_value=False) as attempt, redirect_stdout(StringIO()):
            with self.assertRaisesRegex(SystemExit, "changed again"):
                beta.build(distribution=False)
            self.assertEqual(attempt.call_count, 2)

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
            self.assertEqual(cargo["dependencies"]["model-catalog"]["rev"], rev)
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

            def upstream(pin, **options):
                if pin["location"] == libraries.LLAMA_URL:
                    return {"state": {"revision": "a" * 40}}
                if pin["location"].endswith("/fritz.git"):
                    raise subprocess.CalledProcessError(1, "git")
                if pin["location"].endswith("/swift-settings-ui.git"):
                    return {"state": {"version": "99.0.0"}}
                return pin

            with (
                patch("libraries.checkout_info", return_value=("2026-12-28", "Commit subject")),
                patch("libraries.latest", side_effect=upstream),
                patch("libraries.upstream_info", return_value=("2026-12-29", "New llama.cpp title")) as info,
            ):
                libraries.report()
                info.assert_called_once()
        header, *rows = output.getvalue().splitlines()
        column = slice(header.index("Out of date"), header.index("Date (UTC)"))
        index = next(i for i, row in enumerate(rows) if row.startswith("llama.cpp "))
        latest = rows.pop(index + 1)
        self.assertEqual(latest[column].strip(), "Latest")
        self.assertEqual(latest[header.index("Date (UTC)"):], "2026-12-29  New llama.cpp title")
        updates = {row.split()[0]: row[column].strip() for row in rows[:-1]}
        self.assertEqual(updates.pop("llama.cpp"), "a" * 12)
        self.assertEqual(updates.pop("fritz"), "unknown")
        self.assertEqual(updates.pop("swift-settings-ui"), "99.0.0")
        self.assertEqual(set(updates.values()), {""})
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
