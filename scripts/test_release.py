from contextlib import ExitStack
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

import release
from release import BUNDLE_ID, SPARKLE, parse_channel


class AppcastTests(unittest.TestCase):
    def setUp(self):
        self.channel = ET.Element("channel")
        self.bundle = ET.SubElement(self.channel, SPARKLE + "bundleIdentifier")
        self.bundle.text = BUNDLE_ID

    def add(self, build, version, channel=None):
        item = ET.SubElement(self.channel, "item")
        ET.SubElement(item, SPARKLE + "version").text = str(build)
        ET.SubElement(item, SPARKLE + "shortVersionString").text = version
        if channel:
            ET.SubElement(item, SPARKLE + "channel").text = channel
        enclosure = ET.SubElement(item, "enclosure", length="240",
                                  url=f"https://hancho.app/updates/Hancho-{version}.dmg")
        enclosure.set(SPARKLE + "edSignature", "signature")
        return enclosure

    def test_untagged_release_and_tagged_beta_share_a_feed(self):
        self.add(3, "0.1.0")
        self.add(2, "0.1.0-beta.1", "beta")
        self.assertEqual(parse_channel(self.channel), {
            3: ("0.1.0", 240, "signature"), 2: ("0.1.0-beta.1", 240, "signature"),
        })

    def test_beta_must_never_appear_on_release(self):
        self.add(2, "0.1.0-beta.1")
        with self.assertRaisesRegex(SystemExit, "channel"):
            parse_channel(self.channel)

    def test_will_not_overwrite_a_build(self):
        self.add(2, "0.1.0-beta.1", "beta")
        self.add(2, "0.1.0")
        with self.assertRaisesRegex(SystemExit, "version"):
            parse_channel(self.channel)

    def test_wrong_app_or_download_origin_is_rejected(self):
        enclosure = self.add(3, "0.1.0")
        self.bundle.text = "test.other"
        with self.assertRaisesRegex(SystemExit, "bundle identifier"):
            parse_channel(self.channel)
        self.bundle.text = BUNDLE_ID
        enclosure.set("url", "https://example.org/Hancho-0.1.0.dmg")
        with self.assertRaisesRegex(SystemExit, "download URL"):
            parse_channel(self.channel)


class CredentialsTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.directory = self.home / "Library/Application Support/Fritz Release"
        self.directory.mkdir(parents=True)
        self.keychain = self.directory / "signing.keychain-db"
        stack.enter_context(patch.dict(os.environ, {"HOME": str(self.home)}, clear=True))
        self.helper = stack.enter_context(patch("release.helper"))
        self.output = stack.enter_context(patch("release.output"))

    def test_fritz_enablement_alone_does_not_select_hancho(self):
        (self.directory / "enabled").touch()
        os.environ["HANCHO_SIGNING_KEYCHAIN"] = "/legacy"
        self.assertEqual(release.signing_options(), ["--keychain", "/legacy"])
        release.notary("history")
        self.assertNotIn("--keychain", self.output.call_args.args)
        self.assertIsNone(release.credentials_dir())

    def test_dedicated_keychain_is_reopened_for_apple_operations(self):
        (self.directory / "hancho-enabled").touch()
        os.environ["HANCHO_SIGNING_KEYCHAIN"] = "/legacy"
        self.assertEqual(release.signing_options(), ["--keychain", self.keychain])
        for action in ["history", "submit", "wait"]:
            release.notary(action)
            self.output.assert_called_with("xcrun", "notarytool", action, *release.PROFILE,
                                           "--keychain", self.keychain, "--output-format", "json")
        self.assertEqual(self.helper.call_count, 4)
        self.helper.assert_called_with("unlock", self.directory)

    def test_explicit_configuration_never_falls_back_to_login(self):
        os.environ["HANCHO_RELEASE_CREDENTIALS_DIR"] = "relative"
        with self.assertRaisesRegex(SystemExit, "absolute"):
            release.signing_options()
        os.environ["HANCHO_RELEASE_CREDENTIALS_DIR"] = "/missing"
        self.helper.side_effect = OSError("locked")
        with self.assertRaisesRegex(OSError, "locked"):
            release.check_sparkle()
        self.output.assert_not_called()

    def test_sparkle_uses_hancho_account_and_checks_published_key(self):
        os.environ["HANCHO_RELEASE_CREDENTIALS_DIR"] = str(self.directory)
        self.output.return_value = "test-signature"
        with patch("release.subprocess.Popen") as popen:
            key = popen.return_value.__enter__.return_value
            key.wait.return_value = 0
            release.check_sparkle()
            self.assertEqual(popen.call_args.args[0], [
                "/usr/bin/security", "find-generic-password", "-a", "hancho",
                "-s", "https://sparkle-project.org", "-w", self.keychain,
            ])
            self.output.assert_called_with(release.TOOLS / "sign_update", "--ed-key-file", "-",
                                           "-p", "Cargo.toml", stdin=key.stdout)
        self.helper.assert_called_with("verify-sparkle", release.PUBLIC_KEY, "test-signature", "Cargo.toml")
