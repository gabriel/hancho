"""Exercise the shared debug app handoff without launching a GUI or using credentials."""

import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

BUNDLE_ID = "dev.fritz.Hancho.session-fixture"


class DebugSessionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.helper = Path(directory.name) / "staged-app"
        subprocess.run(["swiftc", "-swift-version", "6", Path(__file__).with_name("staged-app.swift"),
                        "-o", cls.helper], check=True)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "shared path/Debug/Hancho.app"
        self.app.parent.mkdir(parents=True)
        self.host = Path(directory.name) / "other checkout/Hancho.app"
        self.make_bundle(self.host)
        (self.host / "Contents/PlugIns").mkdir()

    def make_bundle(self, app, identifier=BUNDLE_ID):
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))

    def run_host(self, command):
        return subprocess.run([self.helper, self.app, BUNDLE_ID, BUNDLE_ID + ".12345678",
                               "--test", self.host, "/bin/sh", "-c", command, "sh", self.app],
                              capture_output=True, text=True, timeout=20)

    def test_host_uses_the_shared_path_only_during_the_test(self):
        result = self.run_host('test -d "$1/Contents/PlugIns"')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.app.exists())
        self.assertTrue((self.host / "Contents/PlugIns").is_dir())

    def test_second_checkout_cannot_acquire_the_lock_during_xctest(self):
        result = self.run_host('/usr/bin/lockf -s -k -t 0 "${1%/*}/session.lock" /usr/bin/true')
        self.assertEqual(result.returncode, os.EX_TEMPFAIL, result.stderr)
        subprocess.run(["/usr/bin/lockf", "-k", "-t", "0", self.app.parent / "session.lock",
                        "/usr/bin/true"], check=True)

    def test_failing_test_restores_the_interactive_app_and_returns_its_exit_code(self):
        self.make_bundle(self.app)
        marker = self.app / "Contents/interactive"
        marker.touch()
        result = self.run_host('test ! -e "$1/Contents/interactive" && test -d "$1/Contents/PlugIns" && exit 17')
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertTrue(marker.exists())
        self.assertFalse((self.app / "Contents/PlugIns").exists())
        self.assertEqual({path.name for path in self.app.parent.iterdir()}, {"Hancho.app", "session.lock"})

    def test_unrelated_bundle_is_not_replaced(self):
        self.make_bundle(self.app, "dev.fritz.Hancho")
        result = self.run_host("exit 0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unrelated app", result.stderr)
        self.assertEqual(plistlib.loads((self.app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"],
                         "dev.fritz.Hancho")
