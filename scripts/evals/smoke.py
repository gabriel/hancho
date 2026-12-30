"""Verify installed catalog GGUFs with one fixed streaming chat request per pin."""

import argparse
import json
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
import threading
import tomllib
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path
from time import perf_counter_ns as clock

if __package__:
    from . import compare
else:
    import compare

TEST = dict(id="addition-v1", prompt="What is 17 + 25? Reply with only the number.",
            expected="42", max_tokens=128, think=False)
HOST = "dist/eval-host"
SAMPLER = "dist/eval-memory"
INTERVAL_MS = 100
PRESSURE = ("normal", "warning", "critical", "unknown")
CRASH_SIGNALS = (signal.SIGABRT, signal.SIGBUS, signal.SIGFPE, signal.SIGILL, signal.SIGSEGV, signal.SIGTRAP)


class GenerationError(ValueError):
    """The API reported a failed generation after starting a stream."""


def answer(lines, model_id, start):
    """Check both stream identity and natural completion, even after seeing 42."""
    text = []
    first = done = None
    for line in lines:
        now = clock()
        event = json.loads(line)
        if not done and "error" in event:
            raise GenerationError(event["error"])
        if done or event.get("model") != model_id or not isinstance(event.get("done"), bool):
            raise ValueError("Invalid chat stream")
        message = event["message"]
        if message["role"] != "assistant" or message.get("tool_calls") or message.get("thinking"):
            raise ValueError("Unexpected non-text response")
        chunk = message["content"]
        if first is None and chunk.strip():
            first = now
        text.append(chunk)
        if event["done"]:
            done = event
            end = now
    if not done or done["done_reason"] not in ("length", "stop"):
        raise ValueError("Incomplete chat stream")
    if (any(type(done.get(key)) is not int for key in ("eval_count", "prompt_eval_count"))
            or not (0 <= done["eval_count"] <= TEST["max_tokens"] and done["prompt_eval_count"] > 0)):
        raise ValueError("Invalid token counts")
    reply = "".join(text).strip()
    if reply and not done["eval_count"]:
        raise ValueError("Visible reply with no output tokens")
    if done["done_reason"] == "length":
        status = "truncated"
    elif reply:
        status = "pass" if reply == TEST["expected"] else "mismatch"
    else:
        status = "empty"
    return dict(status=status, reply=reply, ttftNs=first - start if first else None,
                replyNs=end - start, inputTokens=done["prompt_eval_count"], outputTokens=done["eval_count"])


def probe(host, directory, model_id, row, imported_file=None):
    key = secrets.token_hex(32)
    print(key, file=host.stdin, flush=True)
    port = int(host.stdout.readline())
    command = dict(operation="load", directory=str(directory), model=str(imported_file or model_id))
    start = clock()
    print(json.dumps(command), file=host.stdin, flush=True)
    for line in host.stdout:
        event = json.loads(line)
        if event["type"] == "loading":
            continue
        row["loadNs"] = clock() - start
        if event["type"] == "error":
            print(event["message"], file=sys.stderr)
            if event.get("memoryFailure"):
                row.update(status="memory", failure=event["memoryFailure"])
            else:
                row.update(status="load_error")
            return
        if event["type"] != "loaded":
            raise ValueError("Unexpected load event")
        if imported_file:
            # Open GGUF exposes an opaque per-installation API ID. The
            # public result keeps the stable catalog ID and file digest.
            model_id = event["modelID"]
            if not re.fullmatch(r"gguf-[a-f0-9]{24}", model_id):
                raise ValueError("Missing imported model ID")
        elif event["modelID"] != model_id:
            raise ValueError("Unexpected model ID")
        row["buffers"] = event["modelMemory"]
        break
    else:
        # A native assertion ends the isolated host without a load event.
        # Never classify a watchdog, memory monitor or user kill as a crash.
        code = host.wait(timeout=5)
        if -code in CRASH_SIGNALS:
            row.update(status="load_crash", crashSignal=signal.Signals(-code).name)
            return
        raise ValueError("Host quit during load")
    with compare.http(port, "/api/ps", key) as (response, _):
        [loaded] = json.load(response)["models"]
        if loaded["name"] != model_id or loaded["context_length"] != row["buffers"]["contextTokens"]:
            raise ValueError("Wrong active model or context")
        if imported_file and loaded["size"] != imported_file.stat().st_size:
            raise ValueError("Wrong imported model size")
    body = dict(model=model_id, stream=True, think=TEST["think"], options=dict(num_predict=TEST["max_tokens"]),
                messages=[dict(role="user", content=TEST["prompt"])])
    print("serve", file=host.stdin, flush=True)
    try:
        with compare.http(port, "/api/chat", key, body) as (response, started):
            result = answer(response, model_id, started)
    except (GenerationError, RuntimeError) as error:
        # An HTTP error by itself could be a broken harness. Require the
        # matching native failure before recording a generation failure.
        event = json.loads(host.stdout.readline())
        if event["type"] != "error" or event["message"] != "Local API generation failed.":
            raise
        print(error, file=sys.stderr)
        row["status"] = "generation_error"
        return
    event = json.loads(host.stdout.readline())
    if event["type"] != "complete" or any(event["usage"][k] != result[k] for k in ("inputTokens", "outputTokens")):
        raise ValueError("Incomplete host response")
    row.update(result)


def measure(directory, model_id, imported_file=None):
    row = dict(modelId=model_id, date=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    samples = []
    sampler_args = [SAMPLER, "--json", "--interval-ms", str(INTERVAL_MS), "4000"]
    with (subprocess.Popen(sampler_args, text=True, stdout=subprocess.PIPE) as sampler,
          subprocess.Popen([HOST], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host):
        finished = threading.Event()

        def monitor():
            try:
                for line in sampler.stdout:
                    sample = json.loads(line)
                    samples.append(sample)
                    if sample["pressure"] not in PRESSURE[:2]:
                        break
            finally:
                if not finished.is_set():
                    host.kill()

        reader = threading.Thread(target=monitor)
        watchdog = threading.Timer(300, host.kill)
        try:
            samples.append(json.loads(sampler.stdout.readline()))
            if samples[0]["pressure"] not in PRESSURE[:2]:
                raise RuntimeError("Insufficient memory to start safely")
            reader.start()
            watchdog.start()
            probe(host, directory, model_id, row, imported_file)
            if row["status"] == "load_crash":
                return row
            # Include a sample with the model still loaded even for a fast one-token reply.
            samples.append(json.loads(compare.output(SAMPLER, "--json")))
            host.stdin.close()
            if host.wait(timeout=15):
                raise RuntimeError("Unclean host shutdown")
        finally:
            finished.set()
            watchdog.cancel()
            sampler.terminate()
            if reader.is_alive():
                reader.join()
            if host.poll() is None:
                host.kill()
    peak = max((s["pressure"] for s in samples), key=PRESSURE.index)
    if peak not in PRESSURE[:2]:
        raise RuntimeError("Memory pressure interrupted the test")
    row["memory"] = dict(startAvailable=samples[0]["available"], minAvailable=min(s["available"] for s in samples),
                         startFreeAndCached=samples[0]["freeAndCached"],
                         minFreeAndCached=min(s["freeAndCached"] for s in samples),
                         peakPressure=peak, samples=len(samples))
    return row


def machine(reference):
    def sysctl(name):
        return int(compare.output("sysctl", "-n", name))

    [gpu] = json.loads(compare.output("system_profiler", "SPDisplaysDataType", "-json"))["SPDisplaysDataType"]
    sample = json.loads(compare.output(SAMPLER, "--json"))
    return dict(id=reference, model=compare.output("sysctl", "-n", "hw.model"), chip=gpu["sppci_model"],
                architecture=compare.output("uname", "-m"), cpu_cores=sysctl("hw.physicalcpu"),
                performance_cores=sysctl("hw.perflevel0.physicalcpu"),
                efficiency_cores=sysctl("hw.perflevel1.physicalcpu"), gpu_cores=int(gpu["sppci_cores"]),
                memory_bytes=sample["total"], metal_working_set_bytes=sample["metalRecommendation"])


def report(machine_id, run_id, version):
    cargo = tomllib.loads(Path("Cargo.toml").read_text())
    run = dict(id=run_id, machine_id=machine_id, test_id=TEST["id"], catalog_version=version,
               hancho_revision=compare.output("git", "rev-parse", "HEAD"),
               fritz_revision=cargo["dependencies"]["fritz-gguf"]["rev"],
               llama_cpp_revision=Path("scripts/llama-commit.txt").read_text().split()[0],
               macos=compare.output("sw_vers", "-productVersion"), macos_build=compare.output("sw_vers", "-buildVersion"),
               memory_interval_ms=INTERVAL_MS)
    return dict(schema_version=1, machine=machine(machine_id), test=TEST, run=run, results=[])


def artifacts(model):
    return [dict(filename=f["file"], size_bytes=f["size"], sha256=f["sha256"])
            for f in model.get("shards", [model])]


def add_imports(models, run, path):
    """Supplement the bundled pins only with single GGUFs in a shared snapshot."""
    with closing(sqlite3.connect(path.resolve(strict=True).as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        db.row_factory = sqlite3.Row
        [release] = db.execute("SELECT catalog_version FROM catalog WHERE schema_version=2")
        run.update(import_catalog_version=release[0], import_catalog_sha256=compare.digest(path))
        for row in db.execute("""SELECT id, display_name, repository, quantization, archived, source, disk_backed_weight_bytes,
                                 entry_file AS file, entry_sha256 AS sha256, size_bytes AS size
                                 FROM chat_downloads WHERE file_count=1"""):
            if row["id"] in models:
                continue
            if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*\.gguf", row["file"]):
                raise ValueError("Unsafe GGUF filename")
            models[row["id"]] = dict(row) | dict(archived=bool(row["archived"]), imported=True)


def oversized_imports(models, directory, memory, done):
    """Account for absent standalone registry files without claiming a load attempt."""
    return [dict(model_id=key, file=artifacts(pin)[0], reason="larger_than_memory")
            for key, pin in sorted(models.items())
            if key not in done and pin.get("imported") and pin["source"] == "ollama"
            and pin["size"] > memory and not pin["disk_backed_weight_bytes"]
            and not (directory / pin["file"]).is_file()]


def identity(model):
    return dict(model_id=model["id"], display_name=model["display_name"], repository=model["repository"],
                quantization=model["quantization"], archived=model.get("archived", False),
                load_method="file" if model.get("imported") else "catalog", files=artifacts(model))


def verify(directory, model):
    for part in artifacts(model):
        path = directory / part["filename"]
        if path.stat().st_size != part["size_bytes"] or compare.digest(path) != part["sha256"]:
            raise ValueError(f"Wrong size or SHA-256 for {path.name}")


def result(model, row):
    if model["id"] != row["modelId"]:
        raise ValueError("Model ID mismatch")
    if row["status"] == "load_crash":
        return dict(**identity(model), tested_at=row["date"], status=row["status"], crash_signal=row["crashSignal"])
    memory = row["memory"]
    record = dict(**identity(model), tested_at=row["date"], status=row["status"],
                  load_ns=row["loadNs"], memory_samples=memory["samples"], peak_pressure=memory["peakPressure"],
                  start_available_bytes=memory["startAvailable"], min_available_bytes=memory["minAvailable"],
                  start_free_cached_bytes=memory["startFreeAndCached"], min_free_cached_bytes=memory["minFreeAndCached"])
    if failure := row.get("failure"):
        resource = failure["reason"]
        record["resource"] = resource
        if resource in ("metal", "system"):
            # Hancho reports the first limiting resource. A compact context
            # can exceed both budgets, which overlap on Apple silicon.
            fit = failure["fit"]
            record.update(attempted_context_tokens=fit["contextTokens"],
                          required_system_bytes=fit["systemBytes"], system_limit_bytes=fit["systemLimitBytes"],
                          required_metal_bytes=fit["metalBytes"], metal_limit_bytes=fit["metalLimitBytes"])
    if buffers := row.get("buffers"):
        record.update(context_tokens=buffers["contextTokens"], microbatch_tokens=buffers["microbatchTokens"],
                      kv_cache="q8_0" if buffers["quantized"] else "standard",
                      weight_bytes=buffers["weightBytes"], context_bytes=buffers["contextBytes"],
                      compute_bytes=buffers["computeBytes"], mapped_bytes=buffers["mappedBytes"],
                      pageable=buffers["fit"]["pageable"])
    if "reply" in row:
        record.update(answer=row["reply"], input_tokens=row["inputTokens"], output_tokens=row["outputTokens"],
                      reply_ns=row["replyNs"], ttft_ns=row["ttftNs"])
    return record


def save(path, data):
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(data, ensure_ascii=False, allow_nan=False, indent=2) + "\n")
    temp.replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--machine-id", required=True, help="Public alias, e.g. test-mac-01")
    parser.add_argument("--run-id", required=True, help="Unique ID for this batch")
    parser.add_argument("--output", required=True, type=Path, help="Resume if this report exists")
    parser.add_argument("--import-catalog", type=Path, help="Also open standalone GGUFs pinned by this catalog-v2.sqlite")
    parser.add_argument("--model", action="append", help="Catalog ID (repeatable). Default: all installed pins")
    args = parser.parse_args()
    if not all(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", value) for value in (args.machine_id, args.run_id)):
        parser.error("Use lowercase letters, digits and hyphens for machine and run IDs")
    directory = args.directory.resolve(strict=True)
    catalog = json.loads(compare.output(HOST, "--catalog"))
    data = report(args.machine_id, args.run_id, catalog["version"])
    models = {m["id"]: m for m in catalog["models"]}
    if args.import_catalog:
        add_imports(models, data["run"], args.import_catalog)
    done = set()
    if args.output.exists():
        previous = json.loads(args.output.read_text())
        header = {k: v for k, v in previous.items() if k not in ("results", "not_run")}
        if header | {"results": []} != data:
            parser.error("Use a new output file for a different machine, build, run or test")
        for row in previous["results"]:
            key = row["model_id"]
            if key in done or key not in models or any(row.get(k) != v for k, v in identity(models[key]).items()):
                parser.error("Duplicate, unknown or changed pin in previous results")
            done.add(key)
        data = previous
    if args.import_catalog and not args.model:
        data["not_run"] = oversized_imports(models, directory, data["machine"]["memory_bytes"], done)
    ids = args.model or [key for key, model in models.items() if (directory / model["file"]).is_file()]
    if not ids or set(ids) - models.keys():
        parser.error("Choose installed catalog model IDs")
    for key in sorted(set(ids) - done, key=lambda k: (
            bool(models[k].get("imported")), -models[k].get("model_specs", {}).get("catalog_score", {}).get("points", -1),
            models[k]["size"], k)):
        model = models[key]
        print(f"Verifying {key}", file=sys.stderr, flush=True)
        verify(directory, model)
        imported_file = directory / model["file"] if model.get("imported") else None
        trial = result(model, measure(directory, key, imported_file))
        data["results"].append(trial)
        if "not_run" in data:
            data["not_run"] = [r for r in data["not_run"] if r["model_id"] != key]
        save(args.output, data)
        print(key, trial["status"], file=sys.stderr, flush=True)
        if trial["status"] == "load_crash":
            raise SystemExit("Native host crashed during load. Inspect the crash report before resuming.")


if __name__ == "__main__":
    main()
