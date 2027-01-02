"""Compare the two local /api/chat streams with one local GGUF."""

import argparse
import hashlib
import json
import os
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from http.client import HTTPConnection
from pathlib import Path
from time import perf_counter_ns as clock

MODEL = "hancho-eval:latest"
CONTEXT = 32768
LIMIT = 128
PROMPTS = {
    "first": "Write a detailed 500-word guide to planning a community book swap. Include a timeline and a budget.",
    "short": "Explain how a mountain range affects rainfall. In 500 words, walk through the journey of a cloud.",
    "long": "Draft a detailed 500-word restocking plan using this inventory. Start with the shelves with the fewest books.\n"
    + "\n".join(f"Shelf {i}: {i * 17 % 113} books, capacity 120." for i in range(1, 145)),
}


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def source_digest(path):
    # Ollama requires a content-addressed blob name, even for a local import.
    info = path.stat()
    try:
        data = subprocess.check_output(["/usr/bin/xattr", "-p", "dev.fritz.Hancho.verified-sha256",
                                        path.resolve()], stderr=subprocess.DEVNULL)
        stamp = json.loads(data)
        sha = stamp["sha256"]
        if (stamp["size"] == info.st_size and stamp["mtime_ns"] == info.st_mtime_ns
                and isinstance(sha, str) and re.fullmatch("[0-9a-f]{64}", sha)):
            return sha
    except (OSError, subprocess.CalledProcessError, KeyError, TypeError, ValueError):
        pass
    raise ValueError("Ollama requires a blob digest. Run hancho verify ID or supply --source-sha256.")


def weights(home, path, source):
    # Ollama can rewrite a GGUF on import. Both engines open the resulting
    # blob so they see exactly the same tensors, metadata and chat template.
    blobs = home / "models/blobs"
    blobs.mkdir(parents=True)
    # Give Ollama a private copy. Import can update the source blob's dates.
    subprocess.run(["cp", "-c", path.resolve(), blobs / ("sha256-" + source)], check=True)
    create = dict(model=MODEL, files={"model.gguf": "sha256:" + source}, stream=False)
    with server(home) as (port, version), http(port, "/api/create", payload=create) as (response, _):
        if json.load(response)["status"] != "success":
            raise RuntimeError("Ollama import failed")
    manifest = home / "models/manifests/registry.ollama.ai/library/hancho-eval/latest"
    [layer] = [item for item in json.loads(manifest.read_text())["layers"]
               if item["mediaType"] == "application/vnd.ollama.image.model"]
    gguf = home / "model.gguf"
    imported = layer["digest"].removeprefix("sha256:")
    if not re.fullmatch("[0-9a-f]{64}", imported):
        raise ValueError("Invalid Ollama blob name")
    gguf.symlink_to(blobs / ("sha256-" + imported))
    return gguf, source, imported, version


@contextmanager
def http(port, path, key=None, payload=None, *, timeout=120):
    client = HTTPConnection("127.0.0.1", port, timeout=timeout)
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    body = json.dumps(payload) if payload else None
    try:
        started = clock()
        client.request("POST" if body else "GET", path, body, headers)
        response = client.getresponse()
        if response.status != 200:
            raise RuntimeError(response.read().decode())
        yield response, started
    finally:
        client.close()


def stream(lines, started):
    first = last = None
    chunks = 0
    for line in lines:
        now = clock()
        event = json.loads(line)
        if "error" in event or event["message"].get("thinking"):
            raise ValueError(event)
        text = event["message"]["content"]
        if text:
            if first is None:
                if not text.strip():
                    raise ValueError("Leading whitespace obscures first visible token")
                first = now
            last = now
            chunks += 1
        if event["done"]:
            count = event["eval_count"]
            if (first is None or first == last or count != LIMIT
                    or chunks != LIMIT or event["done_reason"] != "length"):
                raise ValueError(f"Expected a full {LIMIT}-token stream: {event}")
            return dict(input=event["prompt_eval_count"], output=count, chunks=chunks,
                        ttftNs=first - started, generationNs=last - first)
    raise ValueError("Incomplete response")


def memory():
    sample = json.loads(output("dist/eval-memory", "--json"))
    return dict(freeAndCached=sample["freeAndCached"], pressure=sample["pressure"])


def measure(port, model, key=None, host=None):
    with http(port, "/api/ps", key) as (response, _):
        [loaded] = json.load(response)["models"]
        if loaded["context_length"] != CONTEXT or loaded["name"] != model:
            raise ValueError(loaded)
    results = {}
    for name, prompt in PROMPTS.items():
        options = {"num_predict": LIMIT}
        if host:
            print("serve", file=host.stdin, flush=True)
        else:
            options.update(num_ctx=CONTEXT, temperature=0, presence_penalty=0, repeat_penalty=1)
        body = dict(model=model, stream=True, think=False, options=options,
                    messages=[dict(role="user", content=prompt)])
        with http(port, "/api/chat", key, body) as (response, started):
            results[name] = stream(response, started)
        if host:
            event = json.loads(host.stdout.readline())
            if event["type"] != "complete":
                raise ValueError(event)
    return dict(after=memory(), **results)


def hancho(gguf):
    key = secrets.token_hex(32)
    with subprocess.Popen(["dist/eval-host"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host:
        print(key, file=host.stdin, flush=True)
        port = int(host.stdout.readline())
        command = json.dumps(dict(operation="load", directory=str(gguf.parent), model=str(gguf)))
        started = clock()
        print(command, file=host.stdin, flush=True)
        for line in host.stdout:
            event = json.loads(line)
            if event["type"] == "loading":
                continue
            if event["type"] != "loaded":
                raise ValueError(event)
            duration = clock() - started
            buffers = event["modelMemory"]
            print("Hancho", port, buffers["contextTokens"], file=sys.stderr)
            model_bytes = sum(buffers[field] for field in ("weightBytes", "contextBytes", "computeBytes"))
            return dict(loadNs=duration, modelBytes=model_bytes, microbatch=buffers["microbatchTokens"],
                        quantizedKV=buffers["quantized"], **measure(port, event["modelID"], key, host))
        raise RuntimeError("Hancho exited during load")


@contextmanager
def server(home):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    env = dict(os.environ, HOME=str(home), OLLAMA_MODELS=str(home / "models"),
               OLLAMA_HOST=f"127.0.0.1:{port}", OLLAMA_NUM_PARALLEL="1",
               OLLAMA_NOPRUNE="1", OLLAMA_NO_CLOUD="1")
    with subprocess.Popen(["ollama", "serve"], env=env, stdout=sys.stderr) as process:
        try:
            for _ in range(100):
                if process.poll() is not None:
                    raise RuntimeError("Ollama exited during startup")
                try:
                    with http(port, "/api/version") as (response, _):
                        version = json.load(response)["version"]
                    break
                except ConnectionRefusedError:
                    time.sleep(0.1)
            else:
                raise TimeoutError("Ollama startup")
            yield port, version
        finally:
            process.terminate()


def ollama(gguf):
    with server(gguf.parent) as (port, _):
        body = dict(model=MODEL, messages=[], stream=False, think=False, options=dict(num_ctx=CONTEXT))
        with http(port, "/api/chat", payload=body) as (response, started):
            loaded = json.load(response)
            duration = clock() - started
            if loaded.get("done_reason") != "load":
                raise ValueError(loaded)
        return dict(loadNs=duration, **measure(port, MODEL))


def output(*args, timeout=None):
    return subprocess.check_output(args, text=True, timeout=timeout).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pairs", type=int, default=10)
    parser.add_argument("--source-sha256", help="Known SHA-256 for the Ollama source blob")
    parser.add_argument("model", type=Path)
    args = parser.parse_args()
    if args.pairs <= 0:
        parser.error("Use a positive number of pairs")
    try:
        source = args.source_sha256 or source_digest(args.model)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if not re.fullmatch("[0-9a-fA-F]{64}", source):
        parser.error("--source-sha256 requires 64 hexadecimal digits")
    with tempfile.TemporaryDirectory() as folder:
        gguf, source, imported, version = weights(Path(folder), args.model, source.lower())
        [gpu] = json.loads(output("system_profiler", "SPDisplaysDataType", "-json"))["SPDisplaysDataType"]
        report = dict(date=datetime.now(timezone.utc).isoformat(timespec="seconds"),
                      chip=gpu["sppci_model"], gpuCores=int(gpu["sppci_cores"]),
                      memoryBytes=int(output("sysctl", "-n", "hw.memsize")),
                      macOS=output("sw_vers", "-productVersion"),
                      hancho=output("git", "rev-parse", "HEAD"), ollama=version,
                      model=args.model.name, sourceSHA256=source, sha256=imported,
                      context=CONTEXT, runs=[])
        # Exercise both paths once before measuring repeat loads. Do not
        # flush OS caches or interrupt any services on the Mac.
        hancho(gguf)
        ollama(gguf)
        for i in range(args.pairs):
            for runner in ((hancho, ollama) if i % 2 == 0 else (ollama, hancho)):
                run = dict(pair=i + 1, engine=runner.__name__, before=memory(), **runner(gguf))
                print(run, file=sys.stderr, flush=True)
                report["runs"].append(run)
        print(json.dumps(report, indent=2))


def stop(signum, frame):
    # Unwind the child process and temporary store context managers.
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    main()
