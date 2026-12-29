"""Check package selection for Hancho builds without launching Xcode, GUI tests or signing."""

import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest


class SwiftDepotBuildTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="Hancho checkout ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        scripts = self.root / "scripts"
        scripts.mkdir()
        for script in ("with-build.sh", "build-app.sh", "release.sh", "swiftdepot_build.py", "libraries.py"):
            shutil.copy2(Path("scripts") / script, scripts)
        self.env = dict(os.environ, PATH=f"{self.root}:/usr/bin:/bin", MACOS_RELEASE_ROOT=str(self.root),
                        HANCHO_BUILD_ROOT=str(self.root / "Builds"),
                        HANCHO_SWIFTDEPOT_CACHE=str(self.root / "Cache"))
        self.env.pop("HANCHO_SWIFT_PM", None)
        self.env.pop("HANCHO_BETA_LIBRARIES", None)
        self.env.pop("HANCHO_SWIFTDEPOT_BUILD", None)
        self.env.pop("HANCHO_BUILD_ACTIVE", None)
        self.env.pop("CONFIGURATION", None)
        self.stub("python3", f'exec {shlex.quote(sys.executable)} "$@"')
        self.stub("cargo", 'echo "$@" > cargo.args')
        self.stub("scripts/swiftdepot.sh", 'echo "$@" > swiftdepot.args; echo "$PWD/My Packages"')
        self.stub("xcodebuild", """printf '%s\\n' "$@" > xcode.args
echo "$HANCHO_SOURCE_PACKAGES" > source-dir
exit 73""")
        self.stub("macos-release", 'echo "$HANCHO_SWIFT_PM" > manager; echo -')

    def stub(self, name, script):
        path = self.root / name
        path.write_text("#!/bin/bash\n" + script + "\n")
        path.chmod(0o700)

    def run_build(self, *args, code=73):
        result = subprocess.run(["scripts/with-build.sh", "scripts/build-app.sh", *args],
                                env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(result.returncode, code, result.stderr)

    def test_bootstrap_preserves_cli_name_and_reuses_the_binary(self):
        self.env.pop("HANCHO_SWIFTDEPOT_CACHE")
        shutil.copy2("scripts/swiftdepot.sh", self.root / "scripts")
        tool = self.root / "tools/swiftdepot"
        (tool / "src").mkdir(parents=True)
        for name in ("Cargo.toml", "Cargo.lock", "src/main.rs"):
            (tool / name).touch()
        self.stub("rustc", "echo test-compiler")
        self.stub("cargo", 'mkdir -p "$CARGO_TARGET_DIR/debug" && cp cli "$CARGO_TARGET_DIR/debug/swiftdepot"')
        self.stub("cli", 'printf "%s\\n" "${0##*/}" "$@"')
        expected = ["swiftdepot", "--cache", str(self.root / "Builds/swiftdepot"), "--help"]
        for _ in range(2):
            output = subprocess.check_output(["scripts/with-build.sh", "scripts/swiftdepot.sh", "--help"],
                                             env=self.env, cwd=self.root, text=True)
            self.assertEqual(output.splitlines(), expected)
            self.stub("cargo", "exit 42")

    def test_xcode_opt_out_uses_native_packages_for_every_debug_step(self):
        self.env["HANCHO_SWIFT_PM"] = "xcode"
        for args in (["--setup"], [], ["--open"], ["--build-tests"]):
            with self.subTest(args=args):
                self.run_build(*args)
                command = (self.root / "xcode.args").read_text().splitlines()
                derived = Path(command[command.index("-derivedDataPath") + 1])
                self.assertEqual(derived.name, "DerivedData")
                self.assertIn("-onlyUsePackageVersionsFromResolvedFile", command)
                self.assertEqual("-resolvePackageDependencies" in command, args == ["--setup"])
                self.assertNotIn("-clonedSourcePackagesDirPath", command)
                self.assertNotIn("COMPILATION_CACHE", " ".join(command))
                self.assertFalse((self.root / "swiftdepot.args").exists())
                if args != ["--setup"]:
                    self.assertEqual((self.root / "source-dir").read_text().strip(), str(derived / "SourcePackages"))
        self.assertEqual((self.root / "cargo.args").read_text().strip(), "fetch --locked")

    def test_local_release_defaults_to_xcode_and_still_allows_explicit_restore(self):
        self.env["CONFIGURATION"] = "release"
        self.stub("python3", "exit 37")  # Never enter the direct Debug compiler.
        self.run_build("--setup")
        self.assertFalse((self.root / "swiftdepot.args").exists())
        self.assertIn("-resolvePackageDependencies", (self.root / "xcode.args").read_text())
        self.run_build()
        self.assertFalse((self.root / "swiftdepot.args").exists())
        self.assertIn("Release", (self.root / "xcode.args").read_text())
        self.env["HANCHO_SWIFT_PM"] = "swiftdepot"
        self.run_build()
        self.assertTrue((self.root / "swiftdepot.args").exists())
        self.assertIn("-clonedSourcePackagesDirPath", (self.root / "xcode.args").read_text())

    def test_debug_setup_build_and_test_host_default_to_the_same_private_packages(self):
        self.run_build("--setup", code=0)
        self.assertFalse((self.root / "xcode.args").exists())
        self.assertEqual((self.root / "cargo.args").read_text().strip(), "fetch --locked")
        setup = (self.root / "swiftdepot.args").read_text()
        self.assertIn("DerivedData-swiftdepot/Packages", setup)
        for args in ([], ["--open"], ["--build-tests"]):
            self.run_build(*args)
            self.assertEqual(setup, (self.root / "swiftdepot.args").read_text())
            command = (self.root / "xcode.args").read_text().splitlines()
            packages = command[command.index("-clonedSourcePackagesDirPath") + 1]
            self.assertEqual(packages, str(self.root / "My Packages"))
            self.assertEqual(packages, (self.root / "source-dir").read_text().strip())
            self.assertIn("-onlyUsePackageVersionsFromResolvedFile", command)
            self.assertIn("-skipPackageUpdates", command)
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", command)
            self.assertIn(f"COMPILATION_CACHE_CAS_PATH={self.root}/Cache/CompilationCache.noindex", command)

    def test_failure_and_unknown_manager_stop_before_xcode(self):
        self.stub("scripts/swiftdepot.sh", "exit 42")
        self.run_build(code=42)
        self.env["HANCHO_SWIFT_PM"] = "typo"
        self.run_build(code=1)
        self.assertFalse((self.root / "xcode.args").exists())

    def test_debug_uses_direct_driver_and_allows_xcode_compilation_with_swiftdepot(self):
        self.stub("python3", """[[ "$2" == scripts/swiftdepot_build.py ]] || exit 1
echo "$@" > driver.args
exit 37""")
        self.run_build(code=37)
        self.assertIn("CODE_SIGNING_ALLOWED=NO build", (self.root / "driver.args").read_text())
        self.assertFalse((self.root / "xcode.args").exists())
        self.env["HANCHO_SWIFTDEPOT_BUILD"] = "xcode"
        self.run_build()
        self.assertIn("-clonedSourcePackagesDirPath", (self.root / "xcode.args").read_text())

    def test_release_setup_resolves_sparkle_in_native_source_packages(self):
        self.env["HANCHO_SWIFT_PM"] = "swiftdepot"
        setup = tomllib.loads(Path("release.toml").read_text())["setup"]
        result = subprocess.run(["scripts/with-build.sh", *setup], env=self.env, cwd=self.root,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 73, result.stderr)
        self.assertFalse((self.root / "swiftdepot.args").exists())
        self.assertIn("-resolvePackageDependencies", (self.root / "xcode.args").read_text())

    def test_beta_update_and_distribution_keep_native_resolution(self):
        self.env["HANCHO_SWIFT_PM"] = "swiftdepot"
        self.run_build("--resolve")
        self.assertNotIn("-onlyUsePackageVersionsFromResolvedFile", (self.root / "xcode.args").read_text())
        self.run_build("--distribution")
        self.env["HANCHO_BETA_LIBRARIES"] = str(self.root / "Libraries")
        self.run_build()
        self.assertFalse((self.root / "swiftdepot.args").exists())
        subprocess.run(["scripts/release.sh", "beta"], env=self.env, cwd=self.root, check=True, capture_output=True)
        self.assertFalse((self.root / "manager").read_text().strip())
