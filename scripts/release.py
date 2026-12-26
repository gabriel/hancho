"""Prepare a notarized Hancho disk image, then publish the verified bytes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import tempfile
import tomllib
import xml.etree.ElementTree as ET

REPO = "gabriel/hancho"
DOMAIN = "https://hancho.app"
BUCKET = "hancho-updates"
IDENTITY = "Developer ID Application: Gabriel Handford (U2622K69A6)"
BUNDLE_ID = "dev.fritz.Hancho"
PUBLIC_KEY = "GYod9Rfb7h916nNs4vDezgJv7fHYNORbuPBx0eSmxDA="
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
VERSION = re.compile(r"\d+\.\d+\.\d+(-beta\.[1-9]\d*)?")
PACKAGES = Path(os.environ["HANCHO_DERIVED_DATA"]) / "SourcePackages"
TOOLS = PACKAGES / "artifacts/sparkle/Sparkle/bin"
FRITZ_SCRIPTS = PACKAGES / "checkouts/fritz/scripts"
HELPER = FRITZ_SCRIPTS / "release-keychain.swift"
RELEASES = Path("dist/releases")
PROFILE = ["--keychain-profile", os.getenv("HANCHO_NOTARY_PROFILE", "REL")]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def output(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def credentials_dir():
    override = os.getenv("HANCHO_RELEASE_CREDENTIALS_DIR")
    if override:
        require(Path(override).is_absolute(), "HANCHO_RELEASE_CREDENTIALS_DIR must be absolute.")
        return Path(override)
    # Reuse the release Mac's Apple credentials only after Hancho has opted in.
    shared = Path.home() / "Library/Application Support/Fritz Release"
    return shared if (shared / "hancho-enabled").is_file() else None


def helper(*args):
    require(HELPER.is_file(), "Run mise setup to resolve the pinned Fritz release helper.")
    run("swift", "-suppress-warnings", HELPER, *args)


def unlock():
    directory = credentials_dir()
    if not directory:
        return []
    helper("unlock", directory)
    return ["--keychain", directory / "signing.keychain-db"]


def signing_options():
    options = unlock()
    if options:
        return options
    legacy = os.getenv("HANCHO_SIGNING_KEYCHAIN")
    return ["--keychain", legacy] if legacy else []


def notary(*args):
    return output("xcrun", "notarytool", *args, *PROFILE, *unlock(), "--output-format", "json")


def sparkle(tool, *args):
    options = unlock()
    if not options:
        return output(TOOLS / tool, "--account", "hancho", *args)
    # Stream the export straight to Sparkle. Never place it in argv, the
    # environment, a temporary file or the output captured by Python.
    with subprocess.Popen(["/usr/bin/security", "find-generic-password", "-a", "hancho",
                           "-s", "https://sparkle-project.org", "-w", options[1]],
                          stdout=subprocess.PIPE) as key:
        result = output(TOOLS / tool, "--ed-key-file", "-", *args, stdin=key.stdout)
        require(key.wait() == 0, "Cannot read the existing Hancho Sparkle key.")
        return result


def check_sparkle():
    if credentials_dir():
        signature = sparkle("sign_update", "-p", "Cargo.toml")
        helper("verify-sparkle", PUBLIC_KEY, signature, "Cargo.toml")
    else:
        require(output(TOOLS / "generate_keys", "--account", "hancho", "-p") == PUBLIC_KEY,
                "Unlock the existing Hancho Sparkle key. Do not generate a replacement.")


def check_credentials():
    notary("history")
    check_sparkle()
    with tempfile.TemporaryDirectory() as tmp:
        probe = shutil.copy("/usr/bin/true", Path(tmp) / "probe")
        run("codesign", "--force", "--sign", IDENTITY, "--timestamp=none", *signing_options(), probe)
        run("codesign", "--verify", "--strict", probe)
    print("Verified Apple notarization, Hancho Sparkle and Developer ID signing.")


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def public_download(path, destination):
    return output("curl", "--silent", "--show-error", "--retry", "3", "--output", destination,
                  "--write-out", "%{http_code}", DOMAIN + path)


def current_feed(destination):
    status = public_download("/appcast.xml", destination)
    if status == "404":
        destination.unlink()
        return {}
    require(status == "200", "Cannot read the current feed.")
    return read_feed(destination)


def read_feed(path):
    sparkle("sign_update", "--verify", path)
    return parse_channel(ET.parse(path).find("channel"))


def parse_channel(channel):
    require(channel is not None and channel.findtext(SPARKLE + "bundleIdentifier") == BUNDLE_ID,
            "Wrong appcast bundle identifier.")
    entries = {}
    for item in channel.findall("item"):
        build = int(item.findtext(SPARKLE + "version"))
        version = item.findtext(SPARKLE + "shortVersionString")
        require(build > 0 and build not in entries and VERSION.fullmatch(version or ""), "Invalid appcast version.")
        expected = "beta" if "-beta." in version else None
        require(item.findtext(SPARKLE + "channel") == expected, "Wrong Sparkle channel.")
        enclosure = item.find("enclosure")
        require(enclosure is not None and enclosure.get("url") == f"{DOMAIN}/updates/Hancho-{version}.dmg",
                "Unexpected download URL.")
        entries[build] = (version, int(enclosure.get("length")), enclosure.attrib[SPARKLE + "edSignature"])
    require(entries, "Empty appcast.")
    return entries


def next_beta(published):
    # Use Fritz's selector without running its CLI, which rewrites the appcast.
    # Hancho must preserve the exact bytes of the signed feed.
    fritz = runpy.run_path(str(FRITZ_SCRIPTS / "next-release.py"))
    parse = fritz["parse_version"]
    base, _, _ = parse(tomllib.loads(Path("Cargo.toml").read_text())["package"]["version"])
    versions = [parse(entry[0]) for entry in published.values()]
    build = max(published, default=1)
    for record in RELEASES.glob("*/work/source.json"):
        source = json.loads(record.read_text())
        require(source["version"] == record.parents[1].name, f"Invalid version in {record}.")
        versions.append(parse(source["version"]))
        build = max(build, fritz["build_number"](str(source["build"])))
    return fritz["next_prerelease"](base, "beta", versions, False), build + 1


def check_github(published, version):
    require(output("gh", "api", f"repos/{REPO}", "--jq", ".permissions.push") == "true",
            f"GitHub publication requires write access to {REPO}.")
    tags = output("gh", "api", "--paginate", f"repos/{REPO}/releases?per_page=100", "--jq", ".[].tag_name")
    known = {"v" + entry[0] for entry in published.values()}
    for tag in tags.splitlines():
        # Existing Hancho releases have no build metadata outside the feed.
        require(tag in known, f"GitHub {tag} is missing from the feed. Finish or reconcile it before publishing.")
    require(not output("git", "ls-remote", "origin", f"refs/tags/v{version}"),
            f"GitHub tag v{version} is already reserved.")


def beta_notes(version, build, commit, published):
    notes = (f"## Hancho {version} (build {build})\n\n"
             "Open the signed and notarized disk image and drag Hancho to Applications. "
             "Requires Apple silicon and macOS 15 or later.\n\n")
    if published:
        previous = published[max(published)][0]
        notes += f"[Changes since {previous}](https://github.com/{REPO}/compare/v{previous}...{commit})\n"
    return notes


def notarize(archive, target, receipt):
    # A retry waits on the original submission instead of uploading it again.
    if not receipt.exists():
        submitted = notary("submit", archive)
        receipt.write_text(submitted)
    submission = json.loads(receipt.read_text())["id"]
    print(f"Waiting for Apple to notarize {target.name} ({submission})")
    result = json.loads(notary("wait", submission))
    require(result["status"] == "Accepted", f"Apple returned {result['status']} for {submission}.")
    run("xcrun", "stapler", "staple", target)
    run("xcrun", "stapler", "validate", target)


def make_image(app, image, work):
    venv = Path("dist/dmg-tools")
    run("python3", "-m", "venv", venv)
    run(venv / "bin/python3", "-m", "pip", "--disable-pip-version-check", "install",
        "--require-hashes", "--only-binary=:all:", "-r", "scripts/dmg-requirements.txt")
    for width, name in [(640, "background.png"), (1280, "background@2x.png")]:
        run("rsvg-convert", "-w", str(width), "-o", work / name, "Resources/Installer.svg")
    draft = work / "installer.dmg"
    draft.unlink(missing_ok=True)
    run(venv / "bin/dmgbuild", "-s", "scripts/dmg-settings.py", "-D", f"app={app}",
        "-D", f"background={work / 'background.png'}", "Hancho", draft)
    run("codesign", "--force", "--timestamp", "--sign", IDENTITY, *signing_options(), draft)
    draft.rename(image)


def verify_image(image, version, build, channel):
    run("hdiutil", "verify", "-quiet", image)
    run("codesign", "--verify", "--strict", image)
    run("xcrun", "stapler", "validate", image)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", "-vv", image)
    with tempfile.TemporaryDirectory() as mount:
        run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, image)
        try:
            app = Path(mount) / "Hancho.app"
            require((Path(mount) / "Applications").readlink() == Path("/Applications"), "Missing installer link.")
            run("codesign", "--verify", "--strict", "--deep", app)
            run("xcrun", "stapler", "validate", app)
            run("spctl", "--assess", "--type", "execute", "-vv", app)
            identity = output("codesign", "-dvvv", app, stderr=subprocess.STDOUT)
            require(f"Authority={IDENTITY}" in identity and "runtime" in identity, "Incorrect Developer ID or runtime.")
            require(output("lipo", "-archs", app / "Contents/MacOS/Hancho") == "arm64", "Expected Apple silicon.")
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            expected = {
                "CFBundleIdentifier": BUNDLE_ID, "CFBundleVersion": str(build),
                "CFBundleShortVersionString": version, "HanchoUpdateChannel": channel,
                "SUFeedURL": f"{DOMAIN}/appcast.xml", "SUPublicEDKey": PUBLIC_KEY,
                "SUEnableAutomaticChecks": True, "SUVerifyUpdateBeforeExtraction": True,
                "SURequireSignedFeed": True, "SURequireFeedBundleIdentifier": True,
                "SUAllowsPackageUpdates": False, "LSMinimumSystemVersion": "15.0",
            }
            for key, value in expected.items():
                require(info.get(key) == value, f"Invalid {key} in the packaged app.")
        finally:
            run("hdiutil", "detach", "-quiet", mount)


def prepare(directory, image, notes, version, build, channel, previous):
    work = directory / "work"
    app = work / "Hancho.app"
    archive = work / "Hancho.zip"
    if not (work / "app.json").exists():
        credentials = credentials_dir()
        print(f"Building Hancho {version} ({build})")
        run("scripts/build-app.sh", "--distribution", env=dict(
            os.environ, CONFIGURATION="release", HANCHO_CHANNEL=channel, HANCHO_CODE_SIGN_IDENTITY=IDENTITY,
            HANCHO_RELEASE_CREDENTIALS_DIR=str(credentials or ""),
            HANCHO_BUILD_NUMBER=str(build), HANCHO_VERSION=version, HANCHO_SPARKLE_PUBLIC_KEY=PUBLIC_KEY,
        ))
        if app.exists():
            shutil.rmtree(app)
        run("ditto", "dist/Hancho.app", app)
        run("ditto", "-c", "-k", "--keepParent", app, archive)
    if not image.exists():
        notarize(archive, app, work / "app.json")
        make_image(app, image, work)
    if not (directory / "SHA256SUMS.txt").exists():
        notarize(image, image, work / "dmg.json")
        (directory / "SHA256SUMS.txt").write_text(f"{sha256(image)}  {image.name}\n")

    # Keep Sparkle's work directory limited to one archive and the verified
    # previous feed. Never modify an XML document after Sparkle has signed it.
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        folder = Path(tmp)
        feed = folder / "appcast.xml"
        if previous.exists():
            shutil.copyfile(previous, feed)
        os.link(image, folder / image.name)
        shutil.copyfile(notes, folder / image.with_suffix(".md").name)
        args = ["--channel", "beta"] if channel == "beta" else []
        sparkle("generate_appcast", "--versions", str(build),
                "--maximum-versions", "0", "--maximum-deltas", "0", "--embed-release-notes",
                "--download-url-prefix", DOMAIN + "/updates/", "--link", DOMAIN + "/", *args, "-o", feed, folder)
        feed.replace(directory / "appcast.xml")


def github_release(version, commit, notes, image, sums, channel):
    tag = "v" + version
    ref = f"refs/tags/{tag}"
    remote = output("git", "ls-remote", "origin", ref)
    if not remote:
        flags = ["--prerelease", "--latest=false"] if channel == "beta" else ["--latest"]
        run("gh", "release", "create", tag, "--repo", REPO, "--title", f"Hancho {version}",
            "--notes-file", notes, "--target", commit, *flags, image, sums)
        remote = output("git", "ls-remote", "origin", ref)
    require(remote.split()[0] == commit, f"{tag} does not match this commit.")
    release = json.loads(output("gh", "release", "view", tag, "--repo", REPO,
                                "--json", "assets,isDraft,isPrerelease,url"))
    require(not release["isDraft"] and release["isPrerelease"] == (channel == "beta"), "Wrong release channel.")
    digests = {a["name"]: a["digest"] for a in release["assets"]}
    for asset in (image, sums):
        require(digests.get(asset.name) == "sha256:" + sha256(asset), f"Unexpected GitHub asset {asset.name}.")
    print("Verified", release["url"])


def wrangler(*args):
    run("./node_modules/.bin/wrangler", *args, cwd="website")


def check_website(*, check_bucket=False):
    run("npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund", cwd="website")
    if check_bucket:
        wrangler("r2", "bucket", "info", BUCKET)
    run("npm", "run", "build", cwd="website")


def check_feed_unchanged(previous, current):
    current_feed(current)
    require(current.exists() == previous.exists() and (not current.exists() or sha256(current) == sha256(previous)),
            "Feed changed during publication. Check the intervening release.")


def publish(directory, image, notes, version, channel, commit, previous):
    feed = directory / "appcast.xml"
    work = directory / "work"
    current = work / "current.xml"
    check_feed_unchanged(previous, current)
    github_release(version, commit, notes, image, directory / "SHA256SUMS.txt", channel)
    # Upload and read the image back first. Updating the feed makes it discoverable.
    key = f"{BUCKET}/updates/{image.name}"
    received = work / "received.dmg"
    wrangler("r2", "object", "put", key, "--remote", "--file", image.resolve(),
             "--content-type", "application/x-apple-diskimage")
    wrangler("r2", "object", "get", key, "--remote", "--file", received.resolve())
    require(sha256(received) == sha256(image), "R2 download differs from the notarized disk image.")
    check_feed_unchanged(previous, current)
    wrangler("r2", "object", "put", f"{BUCKET}/appcast.xml", "--remote", "--file", feed.resolve(),
             "--content-type", "application/xml")
    if os.getenv("HANCHO_DEPLOY_SITE") == "1":
        run("npm", "run", "deploy", cwd="website")
    require(public_download("/appcast.xml", current) == "200" and sha256(current) == sha256(feed),
            "Public feed does not match the signed feed.")
    url = output("curl", "-fsSL", "--proto", "=https", "--retry", "3", "-o", received,
                 "-w", "%{url_effective}", f"{DOMAIN}/download/{channel}")
    require(url == f"{DOMAIN}/updates/{image.name}" and sha256(received) == sha256(image),
            "The public download does not match the GitHub release.")
    print(f"Verified {url}\nSHA-256  {sha256(received)}")


def release_commit():
    require(not output("git", "status", "--porcelain"), "Start with a clean checkout.")
    commit = output("git", "rev-parse", "HEAD")
    require(output("git", "ls-remote", "origin", "refs/heads/main").split()[0] == commit,
            "Release the merged origin/main commit.")
    return commit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["beta", "release", "publish", "check-release-credentials"])
    parser.add_argument("version", nargs="?")
    parser.add_argument("build", type=int, nargs="?")
    args = parser.parse_args()
    if args.action == "check-release-credentials":
        require(not args.version, "The credential check takes no version or build.")
        check_credentials()
        return
    automatic = args.action == "beta" and args.version is None
    if not automatic:
        require(args.version and args.build is not None, "Specify a version and build number.")
        require(VERSION.fullmatch(args.version), "Use X.Y.Z or X.Y.Z-beta.N.")
        channel = "beta" if "-beta." in args.version else "release"
        require(args.action in (channel, "publish"), "Version and task must use the same channel.")
    require(output("uname", "-m") == "arm64", "Prepare Hancho on Apple silicon.")
    commit = release_commit()
    if automatic:
        run("scripts/build-app.sh", "--setup")
    if args.action == "publish":
        check_sparkle()
    else:
        check_credentials()
    with tempfile.TemporaryDirectory() as tmp:
        release(args, automatic, commit, Path(tmp) / "previous.xml")


def release(args, automatic, commit, previous):
    old = current_feed(previous)
    version, build = args.version, args.build
    if automatic:
        version, build = next_beta(old)
        print(f"Preparing and publishing Hancho {version} ({build}) from {commit}")
        check_github(old, version)
        check_website(check_bucket=True)
    elif not old and args.action != "publish":
        require(output("gh", "release", "list", "--repo", REPO, "--limit", "1", "--json", "tagName") == "[]",
                "A GitHub release already exists but the old feed is missing.")
    require(build > max(old, default=1), "The build number must increase across both channels.")
    require(all(entry[0] != version for entry in old.values()), "This version is already published.")
    channel = "beta" if "-beta." in version else "release"
    directory = RELEASES / version
    work = directory / "work"
    require(not automatic or not directory.exists(), f"Inspect existing artifacts in {directory} before continuing.")
    record = work / "source.json"
    source = {"commit": commit, "version": version, "build": build}
    notes = Path(f"docs/releases/{version}.md")
    if record.exists():
        require(json.loads(record.read_text()) == source, "This version has already been prepared from another build.")
        if not notes.is_file():
            notes = work / "notes.md"
    else:
        require(args.action != "publish", "Prepare and notarize this build before publishing.")
        require(automatic or notes.is_file(), f"Missing {notes}.")
        work.mkdir(parents=True, exist_ok=True)
        if not notes.is_file():
            notes = work / "notes.md"
            notes.write_text(beta_notes(version, build, commit, old))
        record.write_text(json.dumps(source))
    require(notes.is_file(), f"Missing {notes}.")

    image = directory / f"Hancho-{version}.dmg"
    if args.action != "publish":
        prepare(directory, image, notes, version, build, channel, previous)
    require((directory / "SHA256SUMS.txt").read_text() == f"{sha256(image)}  {image.name}\n",
            "Checksum mismatch.")
    verify_image(image, version, build, channel)
    entries = read_feed(directory / "appcast.xml")
    require(entries.keys() == old.keys() | {build} and old.items() <= entries.items(), "Feed history changed.")
    new_version, length, signature = entries[build]
    require((new_version, length) == (version, image.stat().st_size), "Archive version or size mismatch.")
    sparkle("sign_update", "--verify", image, signature)
    print(f"Verified {channel} build {build} in {directory}")
    if args.action == "publish":
        check_website()
    if automatic or args.action == "publish":
        require(release_commit() == commit, "Checkout changed during preparation.")
        publish(directory, image, notes, version, channel, commit, previous)


if __name__ == "__main__":
    main()
