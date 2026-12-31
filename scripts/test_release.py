"""Exercise Hancho's release.toml against the pinned CLI without signing or publishing."""

from contextlib import chdir
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

TOOL = Path(os.environ["MACOS_RELEASE_ROOT"])
sys.path.insert(0, str(TOOL))
from project import Project
from signed import SignedRelease


class HanchoReleaseTests(unittest.TestCase):
    def test_automatic_beta_requests_site_deployment_unless_disabled(self):
        wrapper = Path("scripts/release.sh").resolve()
        with tempfile.TemporaryDirectory() as tmp:
            cli = Path(tmp) / "macos-release"
            cli.write_text('#!/bin/bash\necho "$*|${HANCHO_DEPLOY_SITE-unset}"\n')
            cli.chmod(0o700)
            for args, override, expected in [
                (["beta"], {}, "1"),
                (["beta"], {"HANCHO_DEPLOY_SITE": "0"}, "0"),
                (["beta", "0.1.0-beta.2", "3"], {}, "unset"),
                (["release", "0.1.0", "4"], {}, "unset"),
            ]:
                with self.subTest(args=args, override=override):
                    env = {"MACOS_RELEASE_ROOT": tmp, **override}
                    output = subprocess.check_output([wrapper, *args], cwd=tmp, env=env, text=True)
                    self.assertEqual(output.strip(), f"{' '.join(args)}|{expected}")

    def test_distribution_build_receives_the_installed_apps_update_identity(self):
        with patch.dict(os.environ, {"HANCHO_RELEASE_CREDENTIALS_DIR": "/example",
                                     "HANCHO_CODE_SIGN_IDENTITY": "-"}, clear=True):
            project = Project.load()
            env = project.distribution_env("1.0.0-beta.2", 42, "beta")
        self.assertEqual(project.workflow, "signed")
        self.assertEqual(project.bundle_id, "dev.fritz.Hancho")
        self.assertEqual(project.account, "hancho")
        self.assertEqual(env["HANCHO_RELEASE_CREDENTIALS_DIR"], "/example")
        self.assertEqual(env["HANCHO_CHANNEL"], "beta")
        self.assertEqual(env["HANCHO_BUILD_NUMBER"], "42")
        self.assertEqual(env["HANCHO_SPARKLE_FEED_URL"], "https://hancho.app/appcast.xml")
        self.assertEqual(env["HANCHO_SPARKLE_PUBLIC_ED_KEY"], "GYod9Rfb7h916nNs4vDezgJv7fHYNORbuPBx0eSmxDA=")
        self.assertEqual(env["HANCHO_CODE_SIGN_IDENTITY"], "Developer ID Application: Gabriel Handford (U2622K69A6)")

    def test_fritz_enablement_does_not_enable_hancho(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {"HOME": home}, clear=True):
            directory = Path(home) / "Library/Application Support/Fritz Release"
            directory.mkdir(parents=True)
            (directory / "enabled").touch()
            project = Project.load()
            self.assertIsNone(project.credentials())
            (directory / "hancho-enabled").touch()
            self.assertEqual(project.credentials(), directory)

    def test_pinned_selector_reads_the_app_version_and_reserves_local_work(self):
        project = Project.load()
        version = project.base_version()
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            Path("Cargo.toml").write_text(f'[package]\nversion = "{version}"\n')
            release = SignedRelease(project)
            self.assertEqual(release.next_beta({}), (version + "-beta.1", 2))
            work = Path(f"dist/releases/{version}-beta.3/work")
            work.mkdir(parents=True)
            (work / "source.json").write_text('{"version": "' + version + '-beta.3", "build": 7}')
            self.assertEqual(release.next_beta({}), (version + "-beta.4", 8))

    def test_partial_beta_does_not_try_to_publish(self):
        result = subprocess.run([sys.executable, TOOL / "macos-release", "beta", "0.1.0-beta.1"],
                                env={"PATH": ""}, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Specify a version and build number", result.stderr)
