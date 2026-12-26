from contextlib import ExitStack, chdir
import json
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


class BetaTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(chdir(stack.enter_context(tempfile.TemporaryDirectory())))
        Path("Cargo.toml").write_text('[package]\nversion = "0.1.0"\n')
        self.old = {2: ("0.1.0-beta.1", 42, "old")}
        self.version = "0.1.0-beta.2"
        self.commit = "a" * 40
        self.commands = stack.enter_context(patch("release.run"))
        self.output = stack.enter_context(patch("release.output", side_effect=self.command))
        stack.enter_context(patch("release.check_credentials"))
        stack.enter_context(patch("release.check_sparkle"))
        self.current_feed = stack.enter_context(patch("release.current_feed", return_value=self.old))
        self.prepare = stack.enter_context(patch("release.prepare", side_effect=self.stage))
        self.verify = stack.enter_context(patch("release.verify_image"))
        self.feed = stack.enter_context(patch("release.read_feed", return_value={
            **self.old, 3: (self.version, 3, "new"),
        }))
        self.sparkle = stack.enter_context(patch("release.sparkle"))
        self.publish = stack.enter_context(patch("release.publish"))

    def command(self, *args):
        return {
            ("uname", "-m"): "arm64",
            ("git", "status", "--porcelain"): "",
            ("git", "rev-parse", "HEAD"): self.commit,
            ("git", "ls-remote", "origin", "refs/heads/main"): self.commit,
            ("gh", "api", f"repos/{release.REPO}", "--jq", ".permissions.push"): "true",
            ("gh", "api", "--paginate", f"repos/{release.REPO}/releases?per_page=100",
             "--jq", ".[].tag_name"): "v0.1.0-beta.1",
            ("git", "ls-remote", "origin", f"refs/tags/v{self.version}"): "",
        }[args]

    def stage(self, directory, image, notes, version, build, channel, previous):
        image.write_bytes(b"dmg")
        (directory / "SHA256SUMS.txt").write_text(f"{release.sha256(image)}  {image.name}\n")

    def invoke(self, *args):
        with patch("sys.argv", ["release.py", *args]):
            release.main()

    def test_fritz_sequence_and_shared_build_numbers(self):
        self.assertEqual(release.next_beta({}), ("0.1.0-beta.1", 2))
        self.assertEqual(release.next_beta(self.old), (self.version, 3))
        self.old[4] = ("0.1.0", 42, "stable")
        self.assertEqual(release.next_beta(self.old), ("0.1.1-beta.1", 5))
        work = Path("dist/releases/0.1.1-beta.9/work")
        work.mkdir(parents=True)
        (work / "source.json").write_text(json.dumps({"version": "0.1.1-beta.9", "build": 18}))
        self.assertEqual(release.next_beta(self.old), ("0.1.1-beta.10", 19))

    def test_beta_publishes_verified_bytes_and_keeps_notes_for_retry(self):
        self.invoke("beta")
        directory = Path("dist/releases") / self.version
        image = directory / f"Hancho-{self.version}.dmg"
        notes = directory / "work/notes.md"
        self.assertIn(f"compare/v0.1.0-beta.1...{self.commit}", notes.read_text())
        self.commands.assert_any_call("scripts/build-app.sh", "--setup")
        self.verify.assert_called_once_with(image, self.version, 3, "beta")
        self.sparkle.assert_called_once_with("sign_update", "--verify", image, "new")
        self.publish.assert_called_once_with(directory, image, notes, self.version, "beta", self.commit,
                                             self.prepare.call_args.args[-1])
        self.invoke("publish", self.version, "3")
        self.prepare.assert_called_once()
        self.assertEqual(self.publish.call_count, 2)
        self.assertEqual(self.publish.call_args.args[2], notes)

    def test_explicit_beta_prepares_only_with_committed_notes(self):
        notes = Path(f"docs/releases/{self.version}.md")
        notes.parent.mkdir(parents=True)
        notes.write_text("Release highlights")
        self.invoke("beta", self.version, "3")
        self.assertEqual(self.prepare.call_args.args[2], notes)
        self.publish.assert_not_called()

    def test_partial_arguments_never_trigger_publication(self):
        for args in [("beta", self.version), ("publish",), ("release",), ("beta", "0.1.0", "3")]:
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.invoke(*args)
        self.prepare.assert_not_called()
        self.publish.assert_not_called()

    def test_github_release_without_feed_stops_before_build(self):
        self.old.clear()
        with self.assertRaisesRegex(SystemExit, "missing from the feed"):
            self.invoke("beta")
        self.prepare.assert_not_called()
        self.publish.assert_not_called()

    def test_reserved_tag_stops_before_build(self):
        self.output.side_effect = lambda *args: "taken" if args[-1].startswith("refs/tags/") else self.command(*args)
        with self.assertRaisesRegex(SystemExit, "already reserved"):
            self.invoke("beta")
        self.prepare.assert_not_called()
        self.publish.assert_not_called()

    def test_signed_feed_must_match_the_original_bytes(self):
        previous = Path("previous.xml")
        previous.write_bytes(b"original")
        self.current_feed.side_effect = lambda path: path.write_bytes(b"changed")
        with self.assertRaisesRegex(SystemExit, "Feed changed"):
            release.check_feed_unchanged(previous, Path("current.xml"))

    def test_feed_history_failure_stops_before_publication(self):
        del self.feed.return_value[2]
        with self.assertRaisesRegex(SystemExit, "Feed history changed"):
            self.invoke("beta")
        self.publish.assert_not_called()

    def test_main_must_still_match_after_build(self):
        with patch("release.release_commit", side_effect=[self.commit, "b" * 40]):
            with self.assertRaisesRegex(SystemExit, "Checkout changed"):
                self.invoke("beta")
        self.publish.assert_not_called()
