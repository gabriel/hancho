"""Resolve the locked catalog and stage one verified model at a time."""

from contextlib import closing, contextmanager
from functools import cached_property
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

if __package__:
    from . import compare
else:
    import compare


def progress(message):
    print(f"  {message}", file=sys.stderr, flush=True)


class DownloadError(RuntimeError):
    """A pin could not be staged. Other variants can still be checked."""


class WeightError(ValueError):
    """Missing or corrupt files for a single pin. Do not load or overwrite them."""


class Remote:
    """Read one folder shared by a Tailscale peer running mise eval-serve."""

    def __init__(self, address):
        host, _, self.path = address.partition(":")
        if not (re.fullmatch(r"(?:[\w.][\w.-]*@)?[\w][\w.-]*", host)
                and re.fullmatch(r"/[\w ./()-]+", self.path)):
            raise ValueError("Expected --remote host:/absolute/model/folder")
        # Accept existing user@host commands. Access is granted to the device.
        self.host = host.split("@")[-1]

    @cached_property
    def files(self):
        # A fully local or already completed selection can run with the peer offline.
        progress(f"Listing GGUFs on {self.host} in {self.path} over Tailscale")
        return set(self.request("list").splitlines())

    def request(self, action, *args, cwd=None):
        helper = Path("dist/eval-remote").resolve()
        result = subprocess.run([helper, action, self.path, self.host, *args], cwd=cwd,
                                capture_output=True, text=True)
        if result.returncode:
            raise DownloadError(f"Remote {action} from {self.host}:{self.path} failed: {result.stderr.strip()}. "
                                "Check mise eval-serve --allow on the source Mac and TCP port 47423.")
        return result.stderr.strip() if action == "get" else result.stdout

    def copy(self, name, size, staging):
        if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*\.gguf", name):
            raise ValueError("Unsafe GGUF filename")
        progress(f"Copying {name} from {self.host} ({size / 2**30:.2f} GiB)")
        started = time.monotonic()
        finished = threading.Event()

        def monitor():
            while not finished.wait(10):
                try:
                    copied = (staging / name).stat().st_size
                except FileNotFoundError:
                    copied = 0
                elapsed = time.monotonic() - started
                progress(f"Copied {copied / 2**30:.2f} of {size / 2**30:.2f} GiB "
                         f"({copied / size:.0%}) · {copied / 2**20 / elapsed:.1f} MiB/s · {elapsed:.0f}s elapsed")

        reader = threading.Thread(target=monitor)
        reader.start()
        try:
            transport = self.request("get", name, str(size), cwd=staging)
        finally:
            finished.set()
            reader.join()
        progress(f"Copy finished via {transport} in {time.monotonic() - started:.1f}s")


def locked_catalog():
    # Cargo has already fetched the exact database compiled into the release library.
    metadata = json.loads(compare.output("cargo", "metadata", "--locked", "--offline", "--format-version", "1",
                                         "--filter-platform", "aarch64-apple-darwin"))
    [package] = [p for p in metadata["packages"] if p["name"] == "model-catalog"]
    return Path(package["manifest_path"]).parent / "Sources/ModelCatalog/catalog-v2.sqlite"


@contextmanager
def catalog(path):
    with closing(sqlite3.connect(path.resolve(strict=True).as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        db.row_factory = sqlite3.Row
        yield db


def artifacts(model):
    return [dict(filename=f["file"], size_bytes=f["size"], sha256=f["sha256"])
            for f in model.get("shards", [model])]


def transfer_sizes(directory, model, remote):
    copy = download = 0
    for part in artifacts(model):
        name = part["filename"]
        if (directory / name).is_file():
            continue
        if remote and name in remote.files:
            copy += part["size_bytes"]
        else:
            download += part["size_bytes"]
    return copy, download


def verification_stamp(path, part):
    info = path.stat()
    if info.st_size != part["size_bytes"]:
        raise WeightError(f"Wrong size or SHA-256 for {path.name}")
    return dict(size=info.st_size, mtime_ns=info.st_mtime_ns, sha256=part["sha256"])


def cache_entry(path):
    return path.with_name(f".{path.name}.hancho-verified.json")


def remember(path, stamp):
    try:
        with tempfile.TemporaryDirectory(dir=path.parent, prefix=".hancho-eval-") as scratch:
            temp = Path(scratch) / "stamp"
            temp.write_text(json.dumps(stamp) + "\n")
            temp.replace(cache_entry(path))
    except OSError:
        progress(f"Could not save verification for {path.name}. Future runs may recheck it.")


def verify(directory, model, installed=None, fresh=()):
    verified = {}
    for part in artifacts(model):
        name = part["filename"]
        path = directory / name
        local = (installed or directory) / name
        stamp = verification_stamp(path, part)
        if name not in fresh:
            try:
                if json.loads(cache_entry(local).read_bytes()) == stamp:
                    progress(f"Reusing verified SHA-256 for {name}")
                    continue
            except (OSError, ValueError):
                pass
        progress(f"Checking size and SHA-256 of {name}")
        if compare.digest(path) != part["sha256"]:
            raise WeightError(f"Wrong size or SHA-256 for {name}")
        if verification_stamp(path, part) != stamp:
            raise WeightError(f"{name} changed during verification")
        if name in fresh:
            verified[name] = stamp
        else:
            remember(local, stamp)
    return verified


def download_files(path, model):
    # An alternate snapshot may add files, but cannot change a bundled pin.
    with catalog(path) as db:
        parts = db.execute("""SELECT filename, size_bytes, sha256, url FROM download_files
                              WHERE model_id=? ORDER BY ordinal""", (model["id"],)).fetchall()
    if [dict(filename=p["filename"], size_bytes=p["size_bytes"], sha256=p["sha256"])
            for p in parts] != artifacts(model):
        raise ValueError(f"Download manifest differs from {model['id']}")
    for part in parts:
        if not part["url"].startswith(("https://huggingface.co/", "https://registry.ollama.ai/v2/")):
            raise ValueError(f"Unsupported weight source for {model['id']}")
    return parts


def fetch(part, destination):
    progress = ["--progress-bar"] if sys.stderr.isatty() else ["--silent", "--show-error"]
    command = ["curl", "--disable", "--globoff", "--fail", "--location", "--proto", "=https",
               "--proto-redir", "=https", "--connect-timeout", "30", "--speed-time", "90",
               "--speed-limit", "1024", "--max-filesize", str(part["size_bytes"]), *progress,
               "--continue-at", "-", "--output", destination, part["url"]]
    for attempt in range(3):
        if attempt:
            print(f"Retrying {destination.name}", file=sys.stderr)
            time.sleep(2 ** (attempt - 1))
        code = subprocess.run(command).returncode
        received = destination.stat().st_size if destination.is_file() else 0
        if code == 0 and received == part["size_bytes"]:
            return
        if code in (33, 36):  # A server that rejects ranges needs a clean retry.
            destination.unlink(missing_ok=True)
    raise DownloadError(f"curl returned {code}, received {received} of {part['size_bytes']} bytes")


@contextmanager
def prepared(directory, model, download_from=None, keep=False, remote=None):
    """Never write to an existing model or remove anything outside our own temporary directory."""
    copy, download = transfer_sizes(directory, model, remote)
    needed = copy + download
    if not needed:
        verify(directory, model)
        yield directory
        return
    if download and not download_from:
        raise WeightError(f"Missing files for {model['id']} in {directory}. Use --download to fetch them.")
    parts = download_files(download_from, model) if download else artifacts(model)
    directory.mkdir(exist_ok=True)
    if shutil.disk_usage(directory).free < needed + 2**30:
        raise DownloadError(f"Allow {needed / 2**30:.2f} GiB plus 1 GiB free in {directory} for {model['id']}")
    with tempfile.TemporaryDirectory(dir=directory, prefix=".hancho-eval-") as scratch:
        staging = Path(scratch)
        fresh = []
        for part in parts:
            name = part["filename"]
            source = directory / name
            if source.is_file():
                os.link(source, staging / name)
            else:
                if remote and name in remote.files:
                    remote.copy(name, part["size_bytes"], staging)
                else:
                    progress(f"Downloading {name} from the registry ({part['size_bytes'] / 2**30:.2f} GiB)")
                    fetch(part, staging / name)
                fresh.append(name)
        verified = verify(staging, model, directory, fresh)
        if keep:
            progress("Keeping verified copies in the local model folder")
            for name in fresh:
                # A concurrent installation wins. Never overwrite its files.
                os.link(staging / name, directory / name)
                remember(directory / name, verified[name])
        yield staging
