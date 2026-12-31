"""Verify catalog GGUFs with one fixed streaming chat request per pin."""

import argparse
from collections import Counter
import hashlib
import json
import os
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import tomllib
from datetime import datetime, timezone
from pathlib import Path
from time import perf_counter_ns as clock

if __package__:
    from . import compare, weights
else:
    import compare, weights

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


def add_imports(models, run, path):
    """Supplement the bundled pins only with single GGUFs in a shared snapshot."""
    with weights.catalog(path) as db:
        [release] = db.execute("SELECT catalog_version FROM catalog WHERE schema_version=2")
        run.update(import_catalog_version=release[0], import_catalog_sha256=compare.digest(path))
        for row in db.execute("""SELECT d.id, d.display_name, d.repository, d.quantization, d.archived, d.source,
                                 d.status, d.disk_backed_weight_bytes, d.entry_file AS file,
                                 d.entry_sha256 AS sha256, d.size_bytes AS size, c.points
                                 FROM chat_downloads d LEFT JOIN catalog_scores c ON c.model_id=d.id
                                 WHERE d.file_count=1"""):
            if row["id"] in models:
                continue
            if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*\.gguf", row["file"]):
                raise ValueError("Unsafe GGUF filename")
            models[row["id"]] = dict(row) | dict(archived=bool(row["archived"]), imported=True)


def oversized_imports(models, directory, memory, done, remote=None):
    """Account for absent standalone registry files without claiming a load attempt."""
    return [dict(model_id=key, file=weights.artifacts(pin)[0], reason="larger_than_memory")
            for key, pin in sorted(models.items())
            if key not in done and pin.get("imported") and pin["source"] == "ollama"
            and pin["size"] > memory and not pin["disk_backed_weight_bytes"]
            and not (directory / pin["file"]).is_file() and not (remote and pin["file"] in remote.files)]


def identity(model):
    return dict(model_id=model["id"], display_name=model["display_name"], repository=model["repository"],
                quantization=model["quantization"], archived=model.get("archived", False),
                load_method="file" if model.get("imported") else "catalog", files=weights.artifacts(model))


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
    with tempfile.TemporaryDirectory(dir=path.parent) as scratch:
        temp = Path(scratch) / path.name
        temp.write_text(json.dumps(data, ensure_ascii=False, allow_nan=False, indent=2) + "\n")
        temp.replace(path)


def fingerprint(fields):
    return hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()[:16]


def public_id(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", value):
        raise ValueError("Use 1–64 lowercase letters, digits and hyphens for machine and run IDs")
    return value


def local_id(hardware, plan):
    # Key the local file by the public hardware fields so a migrated home on
    # different hardware gets a new ID. Separate Macs with identical specs
    # independently generate random aliases. Never read a serial or hostname.
    root = Path(os.environ.get("HANCHO_DATA_DIR", Path.home() / "Library/Application Support/Hancho"))
    path = root / "Evals" / (fingerprint({k: v for k, v in hardware.items() if k != "id"}) + ".id")
    if not path.exists():
        if plan:
            return "new-mac"
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=path.parent) as scratch:
            new = Path(scratch) / "machine.id"
            new.write_text("mac-" + secrets.token_hex(8) + "\n")
            try:
                os.link(new, path)
            except FileExistsError:
                pass
    return public_id(path.read_text().strip())


def resume(path, data, models):
    done = set()
    if path.exists():
        previous = json.loads(path.read_text())
        if (not isinstance(previous, dict) or not isinstance(previous.get("run"), dict)
                or not isinstance(previous.get("results"), list) or not previous["results"]):
            raise ValueError(f"Expected an existing chat report at {path}")
        if data["run"]["id"] is None:
            data["run"]["id"] = public_id(previous["run"].get("id"))
        header = {k: v for k, v in previous.items() if k not in ("results", "not_run")}
        if header | {"results": []} != data:
            raise ValueError("Use a new output file for a different machine, build, run or test")
        for row in previous["results"]:
            if not isinstance(row, dict) or not row.get("status"):
                raise ValueError("Missing trial outcome in previous results")
            key = row.get("model_id")
            if key in done or key not in models or any(row.get(k) != v for k, v in identity(models[key]).items()):
                raise ValueError("Duplicate, unknown or changed pin in previous results")
            done.add(key)
        data = previous
    elif data["run"]["id"] is None:
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
        data["run"]["id"] = f"{stamp}-{data['machine']['id'][:32]}-{secrets.token_hex(4)}"
    return data, done


def priority(item):
    model, copy, download = item
    score = model.get("points") if model.get("imported") else (
        model.get("model_specs", {}).get("catalog_score", {}).get("points"))
    tier = 2 if download else 1 if copy else 0
    return (tier, -(score if score is not None else -1), model["size"], model["id"])


def queue(args, directory, models, data, done, remote=None):
    if args.model:
        unknown = set(args.model) - models.keys()
        if unknown:
            raise ValueError("Unknown catalog IDs: " + ", ".join(sorted(unknown)))
        selected = set(args.model)
    else:
        selected = set(models)
        if "import_catalog_version" in data["run"]:
            data["not_run"] = oversized_imports(models, directory, data["machine"]["memory_bytes"], done, remote)
            selected.difference_update(r["model_id"] for r in data["not_run"])
    pending = []
    for key in sorted(selected - done):
        model = models[key]
        copy, download = weights.transfer_sizes(directory, model, remote)
        if not args.model:
            if download and not args.download:
                continue
            if model.get("status") == "unavailable":
                print(f"Skipping unavailable pin {key}", file=sys.stderr)
                continue
        pending.append((model, copy, download))
    return sorted(pending, key=priority)


def run(args):
    directory = args.directory.expanduser().resolve()
    if directory.exists() and not directory.is_dir():
        raise ValueError(f"Expected a model directory at {directory}")
    source = args.import_catalog.expanduser() if args.import_catalog else None
    if args.shared and not source:
        source = weights.locked_catalog()
    catalog = json.loads(compare.output(HOST, "--catalog"))
    data = report(args.machine_id, args.run_id, catalog["version"])
    if not args.machine_id:
        data["machine"]["id"] = data["run"]["machine_id"] = local_id(data["machine"], args.plan)
    models = {m["id"]: m for m in catalog["models"]}
    if source:
        add_imports(models, data["run"], source)

    # Keep the default path stable across interruptions, including overnight.
    # New engine, test, OS or catalog revisions automatically start another file.
    mac = data["machine"]
    tag = args.run_id or fingerprint(data)
    output = args.output or Path("dist/evals") / f"{mac['id']}-{tag}.json"
    output = output.expanduser().absolute()
    data, done = resume(output, data, models)
    remote = weights.Remote(args.remote) if args.remote else None
    pending = queue(args, directory, models, data, done, remote)
    if not pending and not done:
        raise ValueError(f"No matching GGUFs in {directory}. Pass a model folder or try "
                         "mise eval --download --model qwen3.5-0.8b-q4_k_m")
    print(f"{mac['id']} · {mac['chip']} · {mac['memory_bytes'] / 2**30:g} GiB · "
          f"Hancho {data['run']['hancho_revision'][:12]} · {TEST['id']}")
    print(f"Models in {directory}")
    print(f"{len(pending)} queued, {len(done)} recorded, {len(data.get('not_run', []))} above RAM and absent")
    if remote or args.download:
        sizes = [copy + download for _, copy, download in pending]
        space = sum(sizes) if args.keep else max(sizes, default=0)
        if remote:
            print(f"Remote copies {sum(copy for _, copy, _ in pending) / 2**30:.2f} GiB")
        downloads = sum(download for _, _, download in pending) if args.download else 0
        print(f"Downloads total {downloads / 2**30:.2f} GiB · up to {space / 2**30:.2f} GiB of new weights")
    if args.plan:
        for model, copy, download in pending:
            state = "remote" if copy else "local"
            if download:
                state = "download" if args.download else "missing"
            print(f"{state:8} {model['size'] / 2**30:7.2f} GiB  {model['id']}  "
                  f"{model['display_name']} {model['quantization']}")
        return

    output.parent.mkdir(parents=True, exist_ok=True)
    print(f"Report {output}", flush=True)
    failed = []
    for index, (model, _, _) in enumerate(pending, 1):
        key = model["id"]
        print(f"[{index}/{len(pending)}] Checking {key}", file=sys.stderr, flush=True)
        try:
            with weights.prepared(directory, model, source if args.download else None, args.keep, remote) as folder:
                imported_file = folder / model["file"] if model.get("imported") else None
                trial = result(model, measure(folder, key, imported_file))
        except weights.DownloadError as error:
            print(f"{key} unavailable for this run. {error}", file=sys.stderr)
            failed.append(key)
            continue
        data["results"].append(trial)
        if "not_run" in data:
            data["not_run"] = [r for r in data["not_run"] if r["model_id"] != key]
        save(output, data)
        print(key, trial["status"], file=sys.stderr, flush=True)
        if trial["status"] == "load_crash":
            raise SystemExit("Native host crashed during load. Inspect the crash report before resuming.")
    counts = Counter(row["status"] for row in data["results"])
    print("Report totals · " + ", ".join(f"{n} {status}" for status, n in sorted(counts.items())))
    if failed:
        raise SystemExit("Repeat the command to retry missing downloads: " + ", ".join(failed))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path, default=os.environ.get("HANCHO_MODELS_DIR") or "~/Models")
    parser.add_argument("--remote", help="Read weights from a Tailscale peer running mise eval-serve at host:/absolute/folder")
    parser.add_argument("--machine-id", type=public_id, help="Override the saved public alias for this Mac")
    parser.add_argument("--run-id", type=public_id, help="Use a separate run ID for a recheck")
    parser.add_argument("--output", type=Path, help="Write or resume a JSON report (default under dist/evals)")
    parser.add_argument("--shared", action="store_true", help="Include standalone pins from the locked catalog")
    parser.add_argument("--import-catalog", type=Path, help="Use a trusted catalog-v2.sqlite for standalone files")
    parser.add_argument("--model", action="append", help="Catalog ID (repeatable). Default: all installed pins")
    parser.add_argument("--plan", action="store_true", help="Preview the queue and transfer size")
    parser.add_argument("--download", action="store_true", help="Stage missing weights one model at a time")
    parser.add_argument("--keep", action="store_true", help="Keep verified downloads")
    args = parser.parse_args()
    if args.keep and not (args.download or args.remote):
        parser.error("--keep requires --download or --remote")
    if args.download and not (args.shared or args.import_catalog):
        parser.error("--download requires --shared or --import-catalog")
    try:
        run(args)
    except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")
    except KeyboardInterrupt:
        parser.exit(130, "Interrupted. Repeat the command to resume completed trials.\n")


if __name__ == "__main__":
    main()
