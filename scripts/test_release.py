import unittest
import xml.etree.ElementTree as ET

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
