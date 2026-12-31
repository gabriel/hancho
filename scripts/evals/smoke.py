"""Verify catalog GGUFs with a streaming chat check or a longer conversation."""

import argparse
from collections import Counter
from contextlib import suppress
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
import time
import tomllib
from datetime import datetime, timezone
from pathlib import Path
from time import perf_counter_ns as clock

if __package__:
    from . import compare, context_checks, weights
else:
    import compare, context_checks, weights

TEST = dict(id="addition-v1", prompt="What is 17 + 25? Reply with only the number.",
            expected="42", max_tokens=128, think=False)
HOST = "dist/eval-host"
SAMPLER = "dist/eval-memory"
INTERVAL_MS = 100
WATCHDOG_SECONDS = 300
SAMPLE_TIMEOUT = 5
PRESSURE = ("normal", "warning", "critical", "unknown")
CRASH_SIGNALS = (signal.SIGABRT, signal.SIGBUS, signal.SIGFPE, signal.SIGILL, signal.SIGSEGV, signal.SIGTRAP)


class GenerationError(ValueError):
    """The API reported a failed generation after starting a stream."""


class TrialInterrupted(ValueError):
    """No valid measurement. Leave this pin pending for a later run."""


def context_test(rows):
    return dict(id=f"context-skills-v1-{rows}", rows=rows, max_tokens=TEST["max_tokens"],
                think=TEST["think"], cases=context_checks.cases(rows))


def answer(lines, model_id, start, expected=TEST["expected"]):
    """Check both stream identity and natural completion, even after seeing the expected answer."""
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
    status = "truncated" if done["done_reason"] == "length" else context_checks.verdict(reply, expected)
    return dict(status=status, reply=reply, ttftNs=first - start if first else None,
                replyNs=end - start, inputTokens=done["prompt_eval_count"], outputTokens=done["eval_count"])


def probe(host, directory, model_id, row, imported_file=None, test=TEST, begin=None):
    key = secrets.token_hex(32)
    print(key, file=host.stdin, flush=True)
    port = int(host.stdout.readline())
    command = dict(operation="load", directory=str(directory), model=str(imported_file or model_id))
    weights.progress("Loading verified weights into a fresh Hancho host")
    milestone = 0
    start = clock()
    print(json.dumps(command), file=host.stdin, flush=True)
    for line in host.stdout:
        event = json.loads(line)
        if event["type"] == "loading":
            percent = int(100 * event.get("fraction", 0))
            if percent >= milestone + 25:
                weights.progress(f"Loading {percent}%")
                milestone = percent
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
        reason = signal.Signals(-code).name if code < 0 else f"exit code {code}"
        message = f"Host quit during load ({reason}, {(clock() - start) / 1e9:.1f}s)"
        if -code in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            raise ValueError(message)
        raise TrialInterrupted(message)
    with compare.http(port, "/api/ps", key) as (response, _):
        [loaded] = json.load(response)["models"]
        if loaded["name"] != model_id or loaded["context_length"] != row["buffers"]["contextTokens"]:
            raise ValueError("Wrong active model or context")
        if imported_file and loaded["size"] != imported_file.stat().st_size:
            raise ValueError("Wrong imported model size")
    buffers = row["buffers"]
    weights.progress(f"Loaded in {row['loadNs'] / 1e9:.1f}s · {loaded['context_length']:,} token context")
    if "weightBytes" in buffers:
        cache = "Q8" if buffers["quantized"] else "standard"
        weights.progress(f"Buffers · {buffers['weightBytes'] / 2**30:.2f} GiB weights · "
                         f"{buffers['contextBytes'] / 2**30:.2f} GiB context ({cache} KV) · "
                         f"{buffers['computeBytes'] / 2**30:.2f} GiB compute")
    if "cases" not in test:
        if begin:
            begin(test["id"])
        weights.progress(f"Turn 1/1 · {test['prompt']}")
        messages = [dict(role="user", content=test["prompt"])]
        row.update(chat(host, port, key, model_id, messages, test["expected"]))
        return

    row["cases"] = []
    for i, check in enumerate(test["cases"], 1):
        if begin:
            begin(check["id"])
        messages = check["messages"]
        weights.progress(f"Check {i}/{len(test['cases'])} · {check['skill'].replace('_', ' ')} ({check['id']}) · "
                         f"{messages[-1]['content']}")
        reply = chat(host, port, key, model_id, messages, check["expected"])
        row["cases"].append(dict(id=check["id"], skill=check["skill"], **reply))
    row["scores"] = context_checks.scores(row["cases"])
    row["status"] = context_checks.completion(row["scores"])


def chat(host, port, key, model_id, messages, expected):
    body = dict(model=model_id, stream=True, think=TEST["think"], options=dict(num_predict=TEST["max_tokens"]),
                messages=messages)
    print("serve", file=host.stdin, flush=True)
    try:
        with compare.http(port, "/api/chat", key, body, timeout=WATCHDOG_SECONDS) as (response, started):
            result = answer(response, model_id, started, expected)
    except TimeoutError as error:
        raise TrialInterrupted("Timed out waiting for the chat stream") from error
    except (GenerationError, RuntimeError) as error:
        # An HTTP error by itself could be a broken harness. Require the
        # matching native failure before recording a generation failure.
        event = json.loads(host.stdout.readline())
        if event["type"] != "error" or event["message"] != "Local API generation failed.":
            raise
        print(error, file=sys.stderr)
        # Ollama's wire format includes only the error message.
        overflow = re.search(r"The prompt and output require (\d+) tokens\. The loaded context has (\d+)\.", str(error))
        if overflow and len(messages) > 1:
            return dict(status="context_limit", requiredTokens=int(overflow[1]))
        return dict(status="generation_error")
    event = json.loads(host.stdout.readline())
    if event["type"] != "complete" or any(event["usage"][k] != result[k] for k in ("inputTokens", "outputTokens")):
        raise ValueError("Incomplete host response")
    weights.progress(f"{result['status']} · reply {ascii(result['reply'][:80])} · expected {expected} · "
                     f"{result['inputTokens']:,} input / {result['outputTokens']:,} output tokens · "
                     f"{result['replyNs'] / 1e9:.1f}s")
    return result


def measure(directory, model_id, imported_file=None, test=TEST):
    row = dict(modelId=model_id, date=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    samples = []
    # The monitor must outlive even a series of slow, successful long prompts.
    sampler_args = [SAMPLER, "--json", "--interval-ms", str(INTERVAL_MS), str(sys.maxsize)]
    with (subprocess.Popen(sampler_args, text=True, stdout=subprocess.PIPE) as sampler,
          subprocess.Popen([HOST], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host):
        finished = threading.Event()
        ready = threading.Event()
        stops = []
        last_sample = time.monotonic()
        phase = ("load", last_sample)

        def begin(name):
            nonlocal phase
            phase = (name, time.monotonic())

        def stop(error):
            if not finished.is_set() and (not samples or host.poll() is None):
                # Record the cause before killing the host unblocks the probe.
                stops.append(error)
                host.kill()
            ready.set()

        def watch():
            while not finished.wait(INTERVAL_MS / 1000):
                now = time.monotonic()
                name, started = phase
                if now - last_sample > SAMPLE_TIMEOUT:
                    stop(RuntimeError("Memory sampler stopped responding"))
                    return
                if now - started > WATCHDOG_SECONDS:
                    stop(TrialInterrupted(f"Host exceeded the {WATCHDOG_SECONDS}s watchdog during {name}"))
                    return

        def monitor():
            nonlocal last_sample
            started = last = time.monotonic()
            try:
                for line in sampler.stdout:
                    sample = json.loads(line)
                    if sample["pressure"] == "critical":
                        stop(TrialInterrupted("Memory monitor stopped the host at critical pressure"))
                        return
                    if sample["pressure"] not in PRESSURE[:2]:
                        raise RuntimeError("Unknown memory pressure")
                    samples.append(sample)
                    last_sample = now = time.monotonic()
                    ready.set()
                    if now - last >= 15:
                        weights.progress(f"Host running for {now - started:.0f}s · {sample['pressure']} pressure · "
                                         f"{sample['freeAndCached'] / 2**30:.2f} GiB free and cached")
                        last = now
                raise RuntimeError("Memory sampler quit unexpectedly")
            except (OSError, ValueError, KeyError, TypeError, RuntimeError) as error:
                stop(RuntimeError(f"Memory monitoring failed: {error}"))

        reader = threading.Thread(target=monitor)
        watchdog = threading.Thread(target=watch)
        try:
            reader.start()
            watchdog.start()
            ready.wait()
            if stops:
                raise stops[0]
            weights.progress(f"Starting memory monitor · {samples[0]['freeAndCached'] / 2**30:.2f} GiB free and cached "
                             f"· {samples[0]['pressure']} pressure")
            probe(host, directory, model_id, row, imported_file, test, begin)
            if row["status"] == "load_crash":
                return row
            # Include a sample with the model still loaded even for a fast one-token reply.
            begin("shutdown")
            samples.append(json.loads(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT)))
            host.stdin.close()
            if host.wait(timeout=15):
                raise RuntimeError("Unclean host shutdown")
        except Exception as error:
            if stops and error is not stops[0]:
                raise stops[0] from error
            raise
        finally:
            finished.set()
            if host.poll() is None:
                host.kill()
            if watchdog.is_alive():
                watchdog.join()
            sampler.terminate()
            try:
                sampler.wait(timeout=1)
            except subprocess.TimeoutExpired:
                sampler.kill()
            if reader.is_alive():
                reader.join()
            # Popen.__exit__ would otherwise retry a failed flush and mask the stop reason.
            with suppress(BrokenPipeError):
                host.stdin.close()
    peak = max((s["pressure"] for s in samples), key=PRESSURE.index)
    if peak == "critical":
        raise TrialInterrupted("Critical memory pressure during the trial")
    if peak not in PRESSURE[:2]:
        raise RuntimeError("Unknown memory pressure")
    row["memory"] = dict(startAvailable=samples[0]["available"], minAvailable=min(s["available"] for s in samples),
                         startFreeAndCached=samples[0]["freeAndCached"],
                         minFreeAndCached=min(s["freeAndCached"] for s in samples),
                         peakPressure=peak, samples=len(samples))
    return row


def wait_for_memory():
    """Recheck after the host exits and temporary weights have been removed."""
    for attempt in range(31):
        pressure = json.loads(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT))["pressure"]
        if pressure in PRESSURE[:2]:
            return
        if pressure != "critical":
            raise RuntimeError("Cannot confirm safe memory pressure")
        if attempt == 30:
            raise RuntimeError("Memory pressure still critical after 30s. Free memory before resuming.")
        if not attempt:
            print("Waiting for memory pressure to recover", file=sys.stderr)
        time.sleep(1)


def machine(reference):
    def sysctl(name):
        return int(compare.output("sysctl", "-n", name))

    [gpu] = json.loads(compare.output("system_profiler", "SPDisplaysDataType", "-json"))["SPDisplaysDataType"]
    sample = json.loads(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT))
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
    if "cases" in row:
        record["scores"] = row["scores"]
        fields = {"reply": "answer", "inputTokens": "input_tokens", "outputTokens": "output_tokens",
                  "replyNs": "reply_ns", "ttftNs": "ttft_ns", "requiredTokens": "required_tokens"}
        record["cases"] = [{fields.get(k, k): v for k, v in item.items()} for item in row["cases"]]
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


def validate_trial(test, row):
    status = row.get("status")
    if status in ("memory", "load_error", "load_crash"):
        if any(field in row for field in ("cases", "scores", "answer", "context_tokens")):
            raise ValueError("Unexpected measurements after a failed load")
        if status == "load_crash" and row.get("crash_signal") not in tuple(s.name for s in CRASH_SIGNALS):
            raise ValueError("Invalid crash signal")
        return
    window = row.get("context_tokens")
    if type(window) is not int or window < 1:
        raise ValueError("Missing loaded context")
    if "cases" in test:
        context_checks.validate(test, row)
    else:
        if status == "context_limit" or "scores" in row or "cases" in row:
            raise ValueError("Unexpected context result for the single-turn check")
        context_checks.validate_reply(row, test["expected"], test["max_tokens"], window)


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
            if (not isinstance(key, str) or key in done or key not in models
                    or any(row.get(k) != v for k, v in identity(models[key]).items())):
                raise ValueError("Duplicate, unknown or changed pin in previous results")
            try:
                validate_trial(data["test"], row)
            except ValueError as error:
                raise ValueError(f"Invalid trial for {key} in {path}: {error}") from error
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
    skipped = set(args.skip_model or [])
    unknown = (set(args.model or []) | skipped) - models.keys()
    if unknown:
        raise ValueError("Unknown catalog IDs: " + ", ".join(sorted(unknown)))
    if args.model:
        selected = set(args.model)
    else:
        selected = set(models)
        if "import_catalog_version" in data["run"]:
            data["not_run"] = oversized_imports(models, directory, data["machine"]["memory_bytes"], done, remote)
            selected.difference_update(r["model_id"] for r in data["not_run"])
    pending = []
    for key in sorted(selected - done - skipped):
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
    if args.context_rows:
        # Multi-turn timings and outcomes are not single-turn catalog trials.
        data["schema_version"] = "context-skills-v1"
        data["test"] = context_test(args.context_rows)
        data["run"]["test_id"] = data["test"]["id"]
    if not args.machine_id:
        data["machine"]["id"] = data["run"]["machine_id"] = local_id(data["machine"], args.plan)
    models = {m["id"]: m for m in catalog["models"]}
    if source:
        add_imports(models, data["run"], source)

    # Keep the default path stable across interruptions, including overnight.
    # New engine, test, OS or catalog revisions automatically start another file.
    mac = data["machine"]
    tag = args.run_id or fingerprint(data)
    reports = Path("dist/evals/context" if args.context_rows else "dist/evals")
    output = args.output or reports / f"{mac['id']}-{tag}.json"
    output = output.expanduser().absolute()
    data, done = resume(output, data, models)
    remote = weights.Remote(args.remote) if args.remote else None
    pending = queue(args, directory, models, data, done, remote)
    if not pending and not done:
        raise ValueError(f"No matching GGUFs in {directory}. Pass a model folder or try "
                         "mise eval --download --model qwen3.5-0.8b-q4_k_m")
    print(f"{mac['id']} · {mac['chip']} · {mac['memory_bytes'] / 2**30:g} GiB · "
          f"Hancho {data['run']['hancho_revision'][:12]} · {data['test']['id']}")
    if args.context_rows:
        print(f"Independent checks · conversation recall, retrieval from {args.context_rows:,} parcel records, "
              "and multi-step reasoning · 3 cases each")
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
    interrupted = []
    for index, (model, copy, download) in enumerate(pending, 1):
        key = model["id"]
        print(f"[{index}/{len(pending)}] {model['display_name']} {model['quantization']} · "
              f"{model['size'] / 2**30:.2f} GiB · {key}", file=sys.stderr, flush=True)
        started = clock()
        if not copy and not download:
            weights.progress("Using installed weights")
        try:
            with weights.prepared(directory, model, source if args.download else None, args.keep, remote) as folder:
                imported_file = folder / model["file"] if model.get("imported") else None
                trial = result(model, measure(folder, key, imported_file, data["test"]))
        except weights.DownloadError as error:
            print(f"{key} unavailable for this run. {error}", file=sys.stderr)
            failed.append(key)
            continue
        except TrialInterrupted as error:
            print(f"{key} interrupted. {error}. No result saved.", file=sys.stderr)
            interrupted.append(key)
            if index < len(pending):
                wait_for_memory()
            continue
        validate_trial(data["test"], trial)
        data["results"].append(trial)
        if "not_run" in data:
            data["not_run"] = [r for r in data["not_run"] if r["model_id"] != key]
        save(output, data)
        if "scores" in trial:
            weights.progress(context_checks.describe(trial["scores"]))
        if (copy or download) and not args.keep:
            weights.progress("Removed temporary weights")
        pressure = f" · peak pressure {trial['peak_pressure']}" if "peak_pressure" in trial else ""
        weights.progress(f"Saved {key} · {trial['status']}{pressure} · {(clock() - started) / 1e9:.1f}s total")
        if trial["status"] == "load_crash":
            raise SystemExit("Native host crashed during load. Inspect the crash report before resuming.")
    if args.context_rows:
        for record in data["results"]:
            if "scores" in record:
                print(f"{record['model_id']} · {context_checks.describe(record['scores'])}")
    counts = Counter(row["status"] for row in data["results"])
    print("Report totals · " + ", ".join(f"{n} {status}" for status, n in sorted(counts.items())))
    retries = []
    if failed:
        retries.append("missing downloads: " + ", ".join(failed))
    if interrupted:
        retries.append("interrupted trials: " + ", ".join(interrupted))
    if retries:
        raise SystemExit("Repeat the command to retry " + " and ".join(retries))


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
    parser.add_argument("--skip-model", action="append", help="Leave this catalog ID out of the queue (repeatable)")
    parser.add_argument("--context-rows", type=int, help="Score recall, retrieval and reasoning separately. Use 64–4096 parcel records for retrieval.")
    parser.add_argument("--plan", action="store_true", help="Preview the queue and transfer size")
    parser.add_argument("--download", action="store_true", help="Stage missing weights one model at a time")
    parser.add_argument("--keep", action="store_true", help="Keep verified downloads")
    args = parser.parse_args()
    if args.context_rows is not None and not 64 <= args.context_rows <= 4096:
        parser.error("--context-rows must be between 64 and 4096")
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
