"""Exercise cache publication and Swift edits without building or launching the GUI."""

from contextlib import chdir, redirect_stderr
from io import StringIO
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import libraries
import swiftdepot_build as swiftdepot


def write(path, text="data"):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def report(derived, fingerprint="a" * 64, folder="private"):
    packages = derived / "Packages" / folder
    packages.mkdir(parents=True, exist_ok=True)
    write(derived / "swiftdepot.json", json.dumps({
        "schema_version": 1, "packages_path": str(packages), "fingerprint": fingerprint,
    }))


class DebugCacheTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="SwiftDepot checkout "))).resolve()
        self.enterContext(chdir(root))
        self.enterContext(redirect_stderr(StringIO()))
        self.cache = root / "cache"
        self.derived = root / "DerivedData"
        self.source = write("Sources/Hancho/Main.swift", "first")
        report(self.derived)
        for file in ("Hancho.xcodeproj/project.pbxproj", "Hancho.xcodeproj/xcshareddata/scheme",
                     libraries.RESOLVED, "Cargo.toml", "Cargo.lock", "mise.toml", "scripts/build-runtime.sh",
                     "scripts/build-app.sh", "project.yml", "Resources/Info.plist", "native/src/lib.rs",
                     "llama/test.cpp", swiftdepot.BRIDGE, "scripts/swiftdepot_restore.py"):
            write(file)
        self.enterContext(patch.dict(os.environ, HANCHO_SWIFTDEPOT_CACHE=str(self.cache),
                                     HANCHO_DERIVED_DATA=str(self.derived),
                                     FRITZ_LLAMA_SOURCE=str(root / "llama")))
        self.enterContext(patch("swiftdepot_build.supported", return_value=True))
        self.enterContext(patch("swiftdepot_build.subprocess.check_output", return_value="/tools/sdk"))
        self.commands = []
        self.enterContext(patch("swiftdepot_build.run", self.run_tool))

    def run_tool(self, args):
        command = Path(args[0]).name
        if command == "cp":
            subprocess.run(args, check=True)
            return
        self.commands.append(command)
        if command == "xcodebuild":
            project = self.derived / "Build/Intermediates.noindex/Hancho.build/Debug/Hancho.build"
            objects = project / "Objects-normal" / swiftdepot.platform.machine()
            products = self.derived / "Build/Products/Debug"
            write(objects / "Hancho.SwiftFileList", shlex.quote(str(self.source.absolute())))
            write(objects / "Hancho.LinkFileList", f"{objects}/Main.o\n{products}/Kit.o\n")
            write(project / "DerivedSources/libhancho.a")
            write(products / "Kit.o")
            write(products / "Kit.swiftmodule/module")
            write(products / "Sparkle.framework/Modules/module.modulemap")
            write(products / "Hancho.app" / swiftdepot.EXECUTABLE, self.source.read_text())
        elif command == "swiftc":
            mapping = args[args.index("-output-file-map") + 1]
            if self.source.read_text() == "invalid":
                raise SystemExit(37)
            self.assertTrue((args[args.index("-F") + 1] / "Sparkle.framework/Modules/module.modulemap").is_file())
            # Simulate the Swift driver's timestamp-only skip.
            obj = mapping.parent / "Main.o"
            if not obj.exists() or obj.stat().st_mtime_ns < self.source.stat().st_mtime_ns:
                write(obj, self.source.read_text())
        elif command == "clang":
            self.assertTrue(any(Path(p).name == "libhancho.a" for p in args))
            write(args[-1], next(Path(p) for p in args if Path(p).name == "Main.o").read_text())
        else:
            self.fail(f"Unexpected tool {command}")

    def build(self):
        return swiftdepot.build(["xcodebuild"]) / swiftdepot.EXECUTABLE

    def test_hit_edit_preserved_timestamp_and_failed_compile(self):
        self.assertEqual(self.build().read_text(), "first")
        original = self.build()
        self.assertEqual(self.commands, ["xcodebuild"])
        self.source.write_text("second")
        self.assertEqual(self.build().read_text(), "second")
        modified = self.source.stat().st_mtime_ns
        self.source.write_text("third")
        os.utime(self.source, ns=(modified, modified))
        binary = self.build()
        self.assertEqual(binary.read_text(), "third")
        self.assertEqual(original.read_text(), "first")
        self.assertEqual(self.build(), binary)
        self.assertEqual(self.commands, ["xcodebuild", "swiftc", "clang", "swiftc", "clang"])
        self.source.write_text("invalid")
        with self.assertRaisesRegex(SystemExit, "37"):
            self.build()
        self.assertEqual(binary.read_text(), "third")
        self.source.write_text("fixed")
        self.assertEqual(self.build().read_text(), "fixed")

    def test_dependency_key_covers_native_code_toolchain_and_packaging(self):
        def layer(sdk="/sdk"):
            return swiftdepot.build_key(self.derived, "/tools", sdk, swiftdepot.swift_inputs())

        base = layer()
        report(self.derived, folder="new location")
        self.assertEqual(layer(), base)
        report(self.derived, fingerprint="b" * 64, folder="new location")
        self.assertNotEqual(layer(), base)
        report(self.derived)
        self.source.write_text("edit")
        self.assertEqual(layer(), base)
        self.assertNotEqual(layer("/new-sdk"), base)
        with patch.dict(os.environ, RUSTFLAGS="-Copt-level=1"):
            self.assertNotEqual(layer(), base)
        for file in ("native/src/lib.rs", "llama/test.cpp", "Cargo.lock", "Resources/Info.plist",
                     "scripts/swiftdepot_restore.py", libraries.RESOLVED, swiftdepot.BRIDGE):
            write(file, "changed")
            self.assertNotEqual(layer(), base, file)
            write(file)
        write("Sources/Hancho/Added.swift")
        self.assertNotEqual(layer(), base)

    def test_xcode_source_directory_alias(self):
        alias = Path("Source alias")
        alias.symlink_to(Path("Sources").absolute(), target_is_directory=True)
        self.source = alias / "Hancho/Main.swift"
        self.assertEqual(self.build().read_text(), "first")
        self.assertEqual(self.build().read_text(), "first")
        self.assertEqual(self.commands, ["xcodebuild"])

    def test_different_source_with_the_same_name_and_bytes_is_rejected(self):
        self.source = write("Other checkout/Main.swift", "first")
        with self.assertRaisesRegex(SystemExit, "Xcode source list changed"):
            self.build()
        self.assertFalse(list(self.cache.glob("HanchoDebug/*/manifest.json")))

    def test_bad_products_never_reach_signing(self):
        self.build()
        binary = self.build()
        binary.write_text("tampered")
        with self.assertRaisesRegex(SystemExit, "content changed"):
            self.build()
        binary.write_text("first")
        self.source.write_text("edit")
        write(binary.parents[3] / "modules/Kit.o", "tampered")
        with self.assertRaisesRegex(SystemExit, "content changed"):
            self.build()
        self.assertEqual(self.commands, ["xcodebuild"])

    def test_cross_worktree_relinks_from_shared_modules(self):
        self.build()
        second = self.derived / "second"
        shutil.copytree(Path.cwd(), second, ignore=shutil.ignore_patterns("cache", "DerivedData"))
        report(self.derived / "other")
        with chdir(second), patch.dict(os.environ, HANCHO_DERIVED_DATA=str(self.derived / "other")):
            self.assertEqual(self.build().read_text(), "first")
        self.assertEqual(self.commands, ["xcodebuild", "swiftc", "clang"])

    def test_escaping_framework_link_is_rejected(self):
        path = Path("Framework")
        path.mkdir()
        (path / "Current").symlink_to(self.source.absolute())
        with self.assertRaisesRegex(ValueError, "escapes"):
            swiftdepot.digest(path)

    def test_failed_xcode_is_not_published(self):
        with patch("swiftdepot_build.run", side_effect=SystemExit(74)), self.assertRaisesRegex(SystemExit, "74"):
            self.build()
        self.assertFalse(list(self.cache.glob("HanchoDebug/*/manifest.json")))
        self.assertEqual(self.build().read_text(), "first")
