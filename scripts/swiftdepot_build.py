"""Hancho's local Debug build adapter. SwiftDepot has already verified the package graph."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import shutil
import subprocess
import sys
import tempfile

from libraries import RESOLVED


PROJECT = Path("Hancho.xcodeproj")
SOURCES = Path("Sources/Hancho")
BRIDGE = SOURCES / "HanchoBridge.h"
EXECUTABLE = "Contents/MacOS/Hancho"


def note(message):
    print(f"swiftdepot: {message}", file=sys.stderr, flush=True)


def profile(phase):
    if os.getenv("HANCHO_BUILD_PROFILE") == "1":
        print(f"hancho-profile {phase}", file=sys.stderr, flush=True)


def run(args):
    # stdout is reserved for the path to the unsigned app.
    result = subprocess.run(args, stdout=sys.stderr)
    if result.returncode:
        raise SystemExit(result.returncode)


def digest(path):
    """Include file names, contents, executable bits and internal framework links."""
    if path.is_symlink():
        raise ValueError(f"Unexpected symlink at {path}")
    if path.is_file():
        with path.open("rb") as f:
            return hashlib.file_digest(f, "sha256").hexdigest()
    root = path.resolve(strict=True)

    def visit(directory):
        entries = []
        with os.scandir(directory) as listing:
            for item in sorted(listing, key=lambda entry: entry.name):
                if item.is_symlink():
                    link = os.readlink(item.path)
                    if os.path.isabs(link) or not Path(item.path).resolve(strict=True).is_relative_to(root):
                        raise ValueError(f"Link escapes {path}: {item.path}")
                    entries.append((item.name, "link", link))
                elif item.is_dir():
                    entries.append((item.name, "dir", visit(item.path)))
                elif item.is_file():
                    with open(item.path, "rb") as f:
                        checksum = hashlib.file_digest(f, "sha256").hexdigest()
                    entries.append((item.name, item.stat().st_mode & 0o111, checksum))
                else:
                    raise ValueError(f"Unsupported file {item.path}")
        return key(entries)

    return visit(path)


def key(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def verify(path, expected):
    if digest(path) != expected:
        raise SystemExit(f"swiftdepot: content changed in {path}. Move the cache entry aside and retry.")


def supported():
    # Only use the direct driver for the Debug settings, frameworks and build
    # phases we implement. A project change must not silently lose build flags.
    if not (PROJECT / "project.pbxproj").is_file():
        return False
    for option in ("XCODE_XCCONFIG_FILE", "TOOLCHAINS", "RUSTC_WRAPPER",
                   "RUSTC_WORKSPACE_WRAPPER", "CARGO_BUILD_TARGET", "SDKROOT"):
        if os.getenv(option):
            note(f"{option} is set")
            return False
    project = json.loads(subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", PROJECT / "project.pbxproj"]))
    settings = []
    for obj in project["objects"].values():
        if obj["isa"] == "XCBuildConfiguration" and obj["name"] == "Debug":
            if "GENERATE_INFOPLIST_FILE" not in obj["buildSettings"]:
                settings.append(obj)
        if obj["isa"] in ("PBXShellScriptBuildPhase", "PBXFrameworksBuildPhase", "PBXResourcesBuildPhase"):
            settings.append(obj)
    fingerprint = key(sorted(settings, key=lambda obj: json.dumps(obj, sort_keys=True)))
    return fingerprint == "cd1544382339b8614de2904e88f7264b08fa01c76d91b24e876b0446b8f6608f"


def swift_inputs():
    # Keep paths as well as bytes here. Debug symbols must point at this
    # checkout. The dependency key below intentionally uses relative paths.
    return {str(s.absolute()): digest(s) for s in sorted(SOURCES.rglob("*.swift"))}


def build_key(cache, packages, tools, sdk, sources):
    # The graph ID includes project, lock, toolchain and architecture. Its
    # receipt covers the actual checkouts and verified remote binary contents.
    files = [
        PROJECT / "project.pbxproj", PROJECT / "xcshareddata", RESOLVED,
        Path("project.yml"), Path("Resources"), Path("native"), BRIDGE,
        Path("Cargo.toml"), Path("Cargo.lock"), Path("mise.toml"),
        Path("scripts/build-runtime.sh"), Path("scripts/build-app.sh"), Path(__file__),
    ]
    for parent in (Path.cwd(), *Path.cwd().parents):
        files.extend(p for p in (parent / ".cargo/config", parent / ".cargo/config.toml") if p.exists())
    cargo = Path(os.getenv("CARGO_HOME", Path.home() / ".cargo"))
    files.extend(p for p in (cargo / "config", cargo / "config.toml") if p.exists())
    llama = Path(os.environ["FRITZ_LLAMA_SOURCE"]).resolve(strict=True)
    options = {k: v for k, v in os.environ.items()
               if k.startswith(("CARGO_PROFILE_", "CARGO_TARGET_", "CARGO_BUILD_", "CMAKE_", "RUSTFLAGS"))
               or k in ("CC", "CXX", "CFLAGS", "CPPFLAGS", "CXXFLAGS", "LDFLAGS", "RUSTC",
                        "CARGO_ENCODED_RUSTFLAGS", "MACOSX_DEPLOYMENT_TARGET", "RUSTUP_TOOLCHAIN")}
    options.pop("CARGO_TARGET_DIR", None)
    return key([packages.name, digest(cache / "graphs" / f"{packages.name}.json"),
                str(tools), str(sdk), platform.machine(), options,
                subprocess.check_output(["rustc", "-Vv"], text=True),
                str(llama), digest(llama), sorted(str(Path(p).relative_to(Path.cwd())) for p in sources),
                [(p.name, digest(p)) for p in files]])


def seed(derived, product, destination, sources):
    """Publish only the outputs Xcode selected, never the writable DerivedData tree."""
    build = derived / "Build/Intermediates.noindex/Hancho.build/Debug/Hancho.build"
    objects = build / "Objects-normal" / platform.machine()
    # Xcode may report /tmp while the checkout uses /private/tmp. Compare
    # physical directories without accepting a renamed or symlinked source.
    paths = shlex.split((objects / "Hancho.SwiftFileList").read_text())
    inputs = [str(p.parent.resolve() / p.name) for p in map(Path, paths)]
    if sorted(inputs) != sorted(sources) or len({Path(p).stem for p in sources}) != len(sources):
        raise SystemExit("swiftdepot: Xcode source list changed. Regenerate the project or use mise build-xcode.")
    links = [Path(line).resolve() for line in (objects / "Hancho.LinkFileList").read_text().splitlines()]
    packages = [p for p in links if p.parent == product.parent]
    if (not packages or {p.stem for p in links if p.parent == objects} != {Path(p).stem for p in sources}
            or any(p.suffix != ".o" or p.parent not in (objects, product.parent) for p in links)):
        raise SystemExit("swiftdepot: unsupported Xcode link inputs. Use mise build-xcode.")
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        staging = Path(temp) / "entry"
        modules = staging / "modules"
        modules.mkdir(parents=True)
        run(["/bin/cp", "-cRp", *packages, *(p.with_suffix(".swiftmodule") for p in packages),
             product.parent / "Sparkle.framework", build / "DerivedSources/libhancho.a", modules])
        run(["/bin/cp", "-cRp", product, staging / "Hancho.app"])
        manifest = {"sources": key(sources), "app": digest(staging / "Hancho.app"),
                    "modules": digest(modules), "link": [p.name for p in packages]}
        (staging / "manifest.json").write_text(json.dumps(manifest))
        staging.rename(destination)


def invalidate_stale_objects(objects, sources):
    # Swift can skip an input whose timestamp was preserved by a checkout
    # or an editor. Discard private Swift outputs if a timestamp would lie,
    # or if an interrupted invocation left no trustworthy record.
    record = objects / "inputs.json"
    previous = json.loads(record.read_bytes()) if record.is_file() else {}
    record.unlink(missing_ok=True)
    current = {path: [checksum, Path(path).stat().st_mtime_ns] for path, checksum in sources.items()}
    if previous.keys() != current.keys() or any(
        checksum != previous[path][0] and stamp <= previous[path][1]
        for path, (checksum, stamp) in current.items()
    ):
        # Different drivers keep build records under different names. Only
        # this worker owns Objects, never the SDK module or shared caches.
        shutil.rmtree(objects)
        objects.mkdir()
    return current


def compile_swift(tools, sdk, modules, scratch, sources):
    """Let Swift's incremental driver determine which dependents need recompiling."""
    objects = scratch / "Objects"
    objects.mkdir(parents=True, exist_ok=True)
    current = invalidate_stale_objects(objects, sources)
    output = {"": {"swift-dependencies": str(objects / "master.swiftdeps")}}
    for path in sources:
        output[path] = {kind: str(objects / (Path(path).stem + ext)) for kind, ext in (
            ("object", ".o"), ("dependencies", ".d"), ("swift-dependencies", ".swiftdeps"))}
    mapping = objects / "outputs.json"
    mapping.write_text(json.dumps(output))
    target = f"{platform.machine()}-apple-macos15.0"
    run([tools / "swiftc", "-module-name", "Hancho", "-swift-version", "6", "-target", target,
         "-sdk", sdk, "-g", "-Onone", "-DDEBUG", "-enable-testing", "-Xcc", "-DDEBUG=1",
         "-enable-experimental-feature", "DebugDescriptionMacro",
         "-Xcc", "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG",
         "-enable-batch-mode", "-incremental", "-emit-dependencies", "-output-file-map", mapping,
         "-import-objc-header", BRIDGE.absolute(), "-I", modules, "-F", modules,
         "-module-cache-path", modules.parent.with_suffix(".modules.noindex"), "-emit-module",
         "-emit-module-path", objects / "Hancho.swiftmodule", "-c", *sources])
    if swift_inputs() != sources:
        raise SystemExit("swiftdepot: Swift inputs changed during compilation")
    (objects / "inputs.json").write_text(json.dumps(current))
    return [output[path]["object"] for path in sources]


def link(tools, sdk, modules, scratch, objects, libraries, binary):
    run([tools / "clang", "-Xlinker", "-reproducible", "-target", f"{platform.machine()}-apple-macos15.0",
         "-isysroot", sdk, "-O0", "-Xlinker", "-no_warn_duplicate_libraries", "-F", modules,
         *objects, *(modules / name for name in libraries),
         "-Wl,-rpath,/usr/lib/swift,-rpath,@loader_path,-rpath,@executable_path/../Frameworks",
         "-rdynamic", "-Xlinker", "-no_deduplicate", "-fobjc-link-runtime",
         "-L", tools.parent / "lib/swift/macosx", "-L/usr/lib/swift",
         "-Xlinker", "-add_ast_path", "-Xlinker", scratch / "Objects/Hancho.swiftmodule",
         modules / "libhancho.a", "-lc++", "-lsqlite3", "-framework", "Sparkle",
         "-framework", "Accelerate", "-framework", "MetalKit", "-framework", "Metal",
         "-framework", "Security", "-framework", "SystemConfiguration", "-o", binary])


def build(command):
    derived = Path(os.environ["HANCHO_DERIVED_DATA"]).resolve()
    product = derived / "Build/Products/Debug/Hancho.app"
    if not supported():
        note("using Xcode for custom build settings")
        profile("xcode")
        run(command)
        return product

    cache = Path(os.environ["HANCHO_SWIFTDEPOT_CACHE"]).resolve()
    packages = Path(os.environ["HANCHO_SOURCE_PACKAGES"])
    tools = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()).parent
    sdk = Path(subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
    sources = swift_inputs()
    layer = build_key(cache, packages, tools, sdk, sources)
    entry = cache / "HanchoDebug" / layer
    entry.parent.mkdir(parents=True, exist_ok=True)
    if not entry.exists():
        with entry.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if not entry.exists():
                note("building Debug dependencies with Xcode")
                profile("xcode")
                run(command)
                profile("publish-dependencies")
                if swift_inputs() != sources or build_key(cache, packages, tools, sdk, sources) != layer:
                    raise SystemExit("swiftdepot: build inputs changed while Xcode was running")
                seed(derived, product, entry, sources)
                return product

    profile("reuse")
    manifest = json.loads((entry / "manifest.json").read_bytes())
    template = entry / "Hancho.app"
    scratch = derived / "SwiftDepot" / layer
    latest = scratch / "latest.json"
    app = scratch / "Hancho.app"
    if latest.is_file():
        previous = json.loads(latest.read_bytes())
        if previous["sources"] == key(sources) and app.is_dir():
            verify(app, previous["app"])
            note("reusing local unsigned Debug app")
            return app
    verify(template, manifest["app"])
    if key(sources) == manifest["sources"]:
        note("reusing unsigned Xcode Debug app")
        return template

    note("compiling Hancho with cached Swift packages and native runtime")
    modules = entry / "modules"
    verify(modules, manifest["modules"])
    if sorted(manifest["link"]) != sorted(p.name for p in modules.glob("*.o")):
        raise SystemExit(f"swiftdepot: incorrect package link inputs in {entry}")
    profile("swiftc")
    objects = compile_swift(tools, sdk, modules, scratch, sources)
    profile("link")
    with tempfile.TemporaryDirectory(dir=scratch) as temp:
        new = Path(temp) / "Hancho.app"
        run(["/bin/cp", "-cRp", template, new])
        (new / EXECUTABLE).unlink()
        link(tools, sdk, modules, scratch, objects, manifest["link"], new / EXECUTABLE)
        if swift_inputs() != sources or build_key(cache, packages, tools, sdk, sources) != layer:
            raise SystemExit("swiftdepot: inputs changed during the build")
        record = Path(temp) / "latest.json"
        record.write_text(json.dumps({"sources": key(sources), "app": digest(new)}))
        latest.unlink(missing_ok=True)
        if app.exists():
            app.rename(Path(temp) / "previous.app")
        new.rename(app)
        record.replace(latest)
    return app


if __name__ == "__main__":
    print(build(sys.argv[1:]))
