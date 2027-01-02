"""Run independent chat checks on catalog GGUFs or use --smoke for addition only."""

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
from http.client import HTTPException
from pathlib import Path
from time import perf_counter_ns as clock

if __package__:
    from . import compare, context_checks, weights
    from .report_checks import CRASH_SIGNALS, unique_fields, validate_trial
else:
    import compare, context_checks, weights
    from report_checks import CRASH_SIGNALS, unique_fields, validate_trial

# Bump for incompatible changes to prompts, scoring or measurements.
EVAL_VERSION = 1
TEST = dict(id="addition-v1", prompt="What is 17 + 25? Reply with only the number.",
            expected="42", max_tokens=128, think=False)
HOST = "dist/eval-host"
SAMPLER = "dist/eval-memory"
INTERVAL_MS = 100
WATCHDOG_SECONDS = 300
INITIAL_CONTEXT = 32_768
MAX_CONTEXT = 262_144  # fritz_gguf::chat::ChatWindow::MAXIMUM
MAX_ROWS = 32_768  # Keep the rendered directory below the Local API's 1 MiB body limit.
# The headless eval build allows extra time for prompts above the initial window.
RETRIEVAL_SECONDS = 600
EXTENDED_RETRIEVAL_SECONDS = 3600
SAMPLE_TIMEOUT = 5
PRESSURE = ("normal", "warning", "critical", "unknown")


class GenerationError(ValueError):
    """The API reported a failed generation after starting a stream."""


class TrialInterrupted(ValueError):
    """No valid measurement. Leave this pin pending for a later run."""


def context_test(rows):
    return dict(id=f"context-skills-v2-{rows}", rows=rows, max_tokens=TEST["max_tokens"],
                think=TEST["think"], cases=context_checks.cases(rows))


def event_object(line):
    event = json.loads(line, object_pairs_hook=unique_fields)
    if not isinstance(event, dict):
        raise ValueError("Expected a JSON object")
    return event


def host_exited(code, phase, start=None):
    reason = signal.Signals(-code).name if code < 0 else f"exit code {code}"
    elapsed = f", {(clock() - start) / 1e9:.1f}s" if start is not None else ""
    message = f"Host quit during {phase} ({reason}{elapsed})"
    if -code in (*CRASH_SIGNALS, signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        raise ValueError(message)
    raise TrialInterrupted(message)


def host_line(host, phase):
    line = host.stdout.readline()
    if not line:
        host_exited(host.wait(timeout=5), phase)
    return line


def answer(lines, model_id, start, expected=TEST["expected"]):
    """Check both stream identity and natural completion, even after seeing the expected answer."""
    text = []
    first = done = None
    for line in lines:
        now = clock()
        event = event_object(line)
        if not done and "error" in event:
            if not isinstance(event["error"], str):
                raise ValueError("Invalid chat error")
            raise GenerationError(event["error"])
        if done or event.get("model") != model_id or not isinstance(event.get("done"), bool):
            raise ValueError("Invalid chat stream")
        message = event.get("message")
        if (not isinstance(message, dict) or message.get("role") != "assistant"
                or not isinstance(message.get("content"), str) or message.get("tool_calls") or message.get("thinking")):
            raise ValueError("Unexpected non-text response")
        chunk = message["content"]
        if first is None and chunk.strip():
            first = now
        text.append(chunk)
        if event["done"]:
            done = event
            end = now
    if not done or done.get("done_reason") not in ("length", "stop"):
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


def probe(host, directory, model_id, row, imported_file=None, test=TEST, begin=None, min_context=0,
          fixed_config=None):
    key = secrets.token_hex(32)
    print(key, file=host.stdin, flush=True)
    port = int(host_line(host, "startup"))
    if not 1 <= port <= 65535:
        raise ValueError("Invalid host port")
    command = dict(operation="load", directory=str(directory), model=str(imported_file or model_id))
    if min_context > INITIAL_CONTEXT or fixed_config:
        command.update(operation="eval_load", context=min_context)
        if fixed_config:
            command["fixed_config"] = fixed_config
        weights.progress(f"Requesting a {min_context:,}-token window with memory checks enabled")
    weights.progress("Loading weights into a fresh Hancho host")
    milestone = 0
    start = clock()
    print(json.dumps(command), file=host.stdin, flush=True)
    for line in host.stdout:
        event = event_object(line)
        if event.get("type") == "loading":
            fraction = event.get("fraction", 0)
            if type(fraction) not in (int, float) or not 0 <= fraction <= 1:
                raise ValueError("Invalid load progress")
            percent = int(100 * fraction)
            if percent >= milestone + 25:
                weights.progress(f"Loading {percent}%")
                milestone = percent
            continue
        row["loadNs"] = clock() - start
        if event.get("type") == "error" and isinstance(event.get("message"), str):
            print(event["message"], file=sys.stderr)
            if event.get("memoryFailure"):
                row.update(status="memory", failure=event["memoryFailure"])
            else:
                row.update(status="load_error")
            return
        if (event.get("type") != "loaded" or not isinstance(event.get("modelID"), str)
                or not isinstance(event.get("modelMemory"), dict)):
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
        host_exited(code, "load", start)
    with compare.http(port, "/api/ps", key) as (response, _):
        models = event_object(response.read()).get("models")
        if not isinstance(models, list) or len(models) != 1 or not isinstance(models[0], dict):
            raise ValueError("Expected exactly one active model")
        loaded = models[0]
        window = loaded.get("context_length")
        if (loaded.get("name") != model_id or type(window) is not int or window < 1
                or window != row["buffers"].get("contextTokens")):
            raise ValueError("Wrong active model or context")
        if imported_file and loaded.get("size") != imported_file.stat().st_size:
            raise ValueError("Wrong imported model size")
    buffers = row["buffers"]
    if fixed_config and (window != min_context or buffers.get("batchTokens") != 512
                         or buffers.get("microbatchTokens") != fixed_config["microbatch_tokens"]
                         or buffers.get("quantized") is not (fixed_config["kv_cache"] == "q8_0")):
        raise ValueError("The host did not load the exact requested window, batch and KV cache")
    weights.progress(f"Loaded in {row['loadNs'] / 1e9:.1f}s · {loaded['context_length']:,} token context")
    if "weightBytes" in buffers:
        cache = "Q8_0" if buffers["quantized"] else "standard"
        weights.progress(f"Buffers · {buffers['weightBytes'] / 2**30:.2f} GiB weights · "
                         f"{buffers['contextBytes'] / 2**30:.2f} GiB context ({cache} KV) · "
                         f"{buffers['computeBytes'] / 2**30:.2f} GiB compute · "
                         f"{buffers['microbatchTokens']} tokens per microbatch")
    if window < min_context:
        # Let measure shut down this healthy host normally, without generating a reply.
        row["status"] = "short_context"
        return
    if "cases" not in test:
        if begin:
            begin(test["id"])
        weights.progress(f"Turn 1/1 · {test['prompt']}")
        messages = [dict(role="user", content=test["prompt"])]
        row.update(chat(host, port, key, model_id, messages, test["expected"]))
        return

    row["cases"] = []
    retrieval_budget = EXTENDED_RETRIEVAL_SECONDS if window > INITIAL_CONTEXT else RETRIEVAL_SECONDS
    for i, check in enumerate(test["cases"], 1):
        budget = retrieval_budget if check["skill"] == "context_retrieval" else WATCHDOG_SECONDS
        if begin:
            begin(check["id"], budget)
        messages = check["messages"]
        weights.progress(f"Check {i}/{len(test['cases'])} · {check['skill'].replace('_', ' ')} ({check['id']}) · "
                         f"{messages[-1]['content']}")
        reply = chat(host, port, key, model_id, messages, check["expected"], budget)
        if parcel := context_checks.matched_parcel(check, reply):
            weights.progress(f"That code belongs to {parcel} in the supplied directory")
        row["cases"].append(dict(id=check["id"], skill=check["skill"], **reply))
    row["scores"] = context_checks.scores(row["cases"])
    row["status"] = context_checks.completion(row["scores"])


def chat(host, port, key, model_id, messages, expected, timeout=WATCHDOG_SECONDS):
    body = dict(model=model_id, stream=True, think=TEST["think"], options=dict(num_predict=TEST["max_tokens"]),
                messages=messages)
    print("serve", file=host.stdin, flush=True)
    try:
        with compare.http(port, "/api/chat", key, body, timeout=timeout) as (response, started):
            result = answer(response, model_id, started, expected)
    except TimeoutError as error:
        raise TrialInterrupted("Timed out waiting for the chat stream") from error
    except (GenerationError, RuntimeError) as error:
        # An HTTP error by itself could be a broken harness. Require the
        # matching native failure before recording a generation failure.
        event = event_object(host_line(host, "generation"))
        if event.get("type") != "error" or event.get("message") != "Local API generation failed.":
            raise
        # Ollama's wire format includes only the error message.
        overflow = re.search(r"The prompt and output require (\d+) tokens\. The loaded context has (\d+)\.", str(error))
        if overflow and len(messages) > 1:
            weights.progress(f"Unscored · need {int(overflow[1]):,} tokens for prompt and output · "
                             f"{int(overflow[2]):,} available")
            return dict(status="context_limit", requiredTokens=int(overflow[1]))
        print(error, file=sys.stderr)
        return dict(status="generation_error")
    event = event_object(host_line(host, "generation"))
    usage = event.get("usage")
    if (event.get("type") != "complete" or not isinstance(usage, dict)
            or any(type(usage.get(k)) is not int or usage[k] != result[k] for k in ("inputTokens", "outputTokens"))):
        raise ValueError("Incomplete host response")
    if type(usage.get("cachedInputTokens")) is not int or usage["cachedInputTokens"] != 0:
        raise ValueError("Expected a fresh prompt with zero cached input tokens")
    weights.progress(f"{result['status']} · reply {ascii(result['reply'][:80])} · expected {expected} · "
                     f"{result['inputTokens']:,} input / {result['outputTokens']:,} output tokens · "
                     f"{result['replyNs'] / 1e9:.1f}s")
    if result["inputTokens"] >= 1024 and result["ttftNs"]:
        seconds = result["ttftNs"] / 1e9
        weights.progress(f"First text in {seconds:.1f}s · {result['inputTokens'] / seconds:.1f} input tokens/s")
    if result["status"] == "mismatch" and re.findall(r"\d+", result["reply"]) == [expected]:
        weights.progress("Expected digits with extra text or punctuation · exact match required")
    return result


def memory_sample(line):
    sample = event_object(line)
    if sample.get("pressure") not in PRESSURE[:3]:
        raise RuntimeError("Unknown memory pressure")
    if sample["pressure"] != "critical" and any(
            type(sample.get(k)) is not int or sample[k] < 0 for k in ("available", "freeAndCached")):
        raise RuntimeError("Missing or invalid memory counters")
    return sample


def measure(directory, model_id, imported_file=None, test=TEST, min_context=0, fixed_config=None):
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
        phase = ("load", last_sample, WATCHDOG_SECONDS)

        def begin(name, budget=WATCHDOG_SECONDS):
            nonlocal phase
            phase = (name, time.monotonic(), budget)

        def stop(error):
            if not finished.is_set() and (not samples or host.poll() is None):
                # Record the cause before killing the host unblocks the probe.
                stops.append(error)
                host.kill()
            ready.set()

        def watch():
            while not finished.wait(INTERVAL_MS / 1000):
                now = time.monotonic()
                name, started, budget = phase
                if now - last_sample > SAMPLE_TIMEOUT:
                    stop(RuntimeError("Memory sampler stopped responding"))
                    return
                if now - started > budget:
                    stop(TrialInterrupted(f"Host exceeded the {budget}s watchdog during {name}"))
                    return

        def monitor():
            nonlocal last_sample
            started = last = time.monotonic()
            try:
                for line in sampler.stdout:
                    sample = memory_sample(line)
                    if sample["pressure"] == "critical":
                        stop(TrialInterrupted("Memory monitor stopped the host at critical pressure"))
                        return
                    samples.append(sample)
                    last_sample = now = time.monotonic()
                    ready.set()
                    if now - last >= 15:
                        name, since, _ = phase
                        weights.progress(f"Host running for {now - started:.0f}s · {name} {now - since:.0f}s · "
                                         f"{sample['pressure']} pressure · "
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
            probe(host, directory, model_id, row, imported_file, test, begin, min_context, fixed_config)
            if row["status"] == "load_crash":
                return row
            # Include a sample with the model still loaded even for a fast one-token reply.
            begin("shutdown")
            final = memory_sample(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT))
            samples.append(final)
            host.stdin.close()
            if host.wait(timeout=15):
                raise RuntimeError("Unclean host shutdown")
        except Exception as error:
            if stops and error is not stops[0]:
                raise stops[0] from error
            if isinstance(error, (ConnectionError, HTTPException)):
                # Retry only confirmed host exits. A live host with a broken
                # protocol indicates a harness error and should stop the sweep.
                try:
                    code = host.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    raise ValueError(f"Lost host connection during {phase[0]}: {error}") from error
                host_exited(code, phase[0])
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
    if row["status"] == "short_context":
        raise TrialInterrupted(f"Loaded {row['buffers']['contextTokens']:,} tokens, need at least {min_context:,}. "
                               "Retry when more memory is free")
    row["memory"] = dict(startAvailable=samples[0]["available"], minAvailable=min(s["available"] for s in samples),
                         startFreeAndCached=samples[0]["freeAndCached"],
                         minFreeAndCached=min(s["freeAndCached"] for s in samples),
                         peakPressure=peak, samples=len(samples))
    if "cases" in test:
        # System-wide counters. The streaming sampler reports traffic since its previous reading.
        row["swap"] = dict(start_swap_bytes=samples[0]["swap"], end_swap_bytes=final["swap"],
                           peak_swap_bytes=max(s["swap"] for s in samples),
                           swap_in_bytes=sum(s.get("swapIn", 0) for s in samples),
                           swap_out_bytes=sum(s.get("swapOut", 0) for s in samples))
    return row


def wait_for_memory():
    """Recheck after the host exits and temporary weights have been removed."""
    for attempt in range(31):
        pressure = event_object(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT)).get("pressure")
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
    sample = event_object(compare.output(SAMPLER, "--json", timeout=SAMPLE_TIMEOUT))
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
                                 d.entry_sha256 AS sha256, d.size_bytes AS size, d.context_tokens AS context, c.points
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
        record.update(row["swap"])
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


# These describe the environment at the start of a run, not the eval protocol.
BUILD_FIELDS = {"hancho_revision", "fritz_revision", "llama_cpp_revision", "macos", "macos_build",
                "catalog_version", "import_catalog_version", "import_catalog_sha256"}


def profile(data):
    run = data["run"]
    return dict(machine=data["machine"], rows=data["test"].get("rows"),
                minimum=run.get("min_context_tokens", 0), fixed=run.get("fixed_config"),
                shared="import_catalog_version" in run)


def default_report(folder, data):
    # Older default names fingerprinted the entire build. Recognize those names
    # without accidentally adopting a user's named recheck.
    prefix = data["machine"]["id"] + "-"
    key = profile(data)
    output = folder / f"{prefix}{fingerprint(key)}.json"
    if output.exists():
        return output
    legacy = []
    for path in folder.glob(f"{prefix}*.json"):
        if not re.fullmatch("[0-9a-f]{16}", path.stem[len(prefix):]):
            continue
        try:
            old = json.loads(path.read_bytes(), object_pairs_hook=unique_fields)
            if profile(old) != key:
                continue
            original = {k: v for k, v in old.items() if k not in ("results", "not_run")}
            original["run"] = old["run"] | {"id": None}
            if path.name == f"{prefix}{fingerprint(original | {'results': []})}.json":
                legacy.append(path)
        except (ValueError, KeyError, TypeError, AttributeError):
            continue
    return max(legacy, key=lambda p: p.stat().st_mtime_ns, default=output)


def read_report(path):
    previous = json.loads(path.read_bytes(), object_pairs_hook=unique_fields)
    if (not isinstance(previous, dict) or not isinstance(previous.get("run"), dict)
            or not isinstance(previous.get("machine"), dict) or not isinstance(previous.get("test"), dict)
            or not isinstance(previous.get("results"), list) or not previous["results"]):
        raise ValueError(f"Expected an existing chat report at {path}")
    return previous


def versioned_report(path, data):
    if not path.exists():
        return path, None
    previous = read_report(path)
    version = previous["run"].get("eval_version", 1)
    if type(version) is not int or version < 1 or version > EVAL_VERSION:
        raise ValueError(f"Invalid or newer eval version at {path}")
    if version == EVAL_VERSION:
        return path, previous
    if profile(previous) != profile(data):
        raise ValueError("Different machine or settings. Choose another --output or --run-id.")
    target = path.with_name(f"{path.stem}.v{EVAL_VERSION}{path.suffix}")
    if run_id := data["run"]["id"]:
        data["run"]["id"] = f"{run_id[:47]}-{fingerprint([run_id, EVAL_VERSION])}"
    if target.exists():
        return target, read_report(target)
    print(f"Eval changed from {version} to {EVAL_VERSION}. Keeping {path} and starting {target}.", file=sys.stderr)
    return target, None


def protocol(report):
    run = {k: type(v) if k in BUILD_FIELDS else v for k, v in report["run"].items()}
    run.setdefault("eval_version", 1)
    return {k: v for k, v in report.items() if k not in ("results", "not_run")} | {"run": run}


def resume(path, data, models, previous):
    done = set()
    if previous is not None:
        if data["run"]["id"] is None:
            data["run"]["id"] = public_id(previous["run"].get("id"))
        minimum = data["run"].get("min_context_tokens", 0)
        saved = previous["run"].get("min_context_tokens", 0)
        if type(saved) is not int or saved != minimum:
            raise ValueError("Different --min-context in the existing report. "
                             "Use a new --output or --run-id for this minimum.")
        fixed_config = data["run"].get("fixed_config")
        if previous["run"].get("fixed_config") != fixed_config:
            raise ValueError("Different --kv-cache or --microbatch in the existing report. "
                             "Use a new --output or --run-id for this configuration.")
        if profile(previous) != profile(data) or protocol(previous) != protocol(data):
            raise ValueError("Use a new output file for a different machine, run or test")
        for row in previous["results"]:
            if not isinstance(row, dict) or not row.get("status"):
                raise ValueError("Missing trial outcome in previous results")
            key = row.get("model_id")
            if (not isinstance(key, str) or key in done or key not in models
                    or any(row.get(k) != v for k, v in identity(models[key]).items())):
                raise ValueError("Duplicate, unknown or changed pin in previous results")
            try:
                validate_trial(data["test"], row, minimum, fixed_config)
            except ValueError as error:
                raise ValueError(f"Invalid trial for {key} in {path}: {error}") from error
            done.add(key)
        data = previous
    elif data["run"]["id"] is None:
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
        data["run"]["id"] = f"{stamp}-{data['machine']['id'][:32]}-{secrets.token_hex(4)}"
    return data, done


def continuation(path, current, models, previous, retry):
    """Validate every source before reusing outcomes. Never rewrite an unversioned report."""
    if retry and previous is None:
        raise ValueError("--retry-load-failures needs an existing report. Select it with --output.")
    data, done = resume(path, current, models, previous)
    if previous is None:
        return path, data, done
    source_id = public_id(data["run"]["id"])
    outcomes = {row["model_id"]: row["status"] for row in data["results"]}
    if "eval_version" not in previous["run"]:
        print(f"Resuming unversioned report as version 1 · preserving {path}")
        path = path.with_name(f"{path.stem}.v1{path.suffix}")
        current["run"]["id"] = "resume-" + fingerprint([source_id, EVAL_VERSION])
        data, added = resume(path, current, models, read_report(path) if path.exists() else None)
        if added & done:
            raise ValueError(f"Duplicate results in legacy continuation {path}")
        done.update(added)
        outcomes.update((r["model_id"], r["status"]) for r in data["results"])
    if not retry:
        return path, data, done

    # Each retry is a new report containing only the new measurements.
    # Read earlier attempts in order so successful retries stay complete.
    attempt = 1
    while True:
        target = path.with_name(f"{path.stem}.retry-{attempt}{path.suffix}")
        current["run"]["id"] = "retry-" + fingerprint([source_id, EVAL_VERSION, attempt])
        if not target.exists():
            break
        prior, _ = resume(target, current, models, read_report(target))
        outcomes.update((r["model_id"], r["status"]) for r in prior["results"])
        attempt += 1
    retryable = {key for key, status in outcomes.items() if status in ("load_error", "load_crash")}
    print(f"{len(retryable)} failed loads eligible for retry · preserving {path}")
    return target, current, set(models) - retryable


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
    below = 0
    for key in sorted(selected - done - skipped):
        model = models[key]
        if args.min_context and model.get("context") and model["context"] < args.min_context:
            if args.model:
                print(f"Skipping {key} · catalog window {model['context']:,} tokens", file=sys.stderr)
            below += 1
            continue
        copy, download = weights.transfer_sizes(directory, model, remote)
        if not args.model:
            if download and not args.download:
                continue
            if model.get("status") == "unavailable":
                print(f"Skipping unavailable pin {key}", file=sys.stderr)
                continue
        pending.append((model, copy, download))
    if below:
        print(f"{below} below the requested {args.min_context:,}-token window in the catalog", file=sys.stderr)
    return sorted(pending, key=priority)


def run(args):
    directory = args.directory.expanduser().resolve()
    if directory.exists() and not directory.is_dir():
        raise ValueError(f"Expected a model directory at {directory}")
    source = args.import_catalog.expanduser() if args.import_catalog else None
    if args.shared and not source:
        source = weights.locked_catalog()
    catalog = event_object(compare.output(HOST, "--catalog"))
    data = report(args.machine_id, args.run_id, catalog["version"])
    data["run"]["eval_version"] = EVAL_VERSION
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
    mac = data["machine"]
    # Failed loads have no measured window. Remember the request even for a named report.
    if args.min_context:
        data["run"]["min_context_tokens"] = args.min_context
    fixed_config = None
    if args.kv_cache:
        fixed_config = dict(kv_cache=args.kv_cache, microbatch_tokens=args.microbatch)
        data["run"]["fixed_config"] = fixed_config
    reports = Path("dist/evals/context" if args.context_rows else "dist/evals")
    output = args.output
    if not output:
        output = reports / f"{mac['id']}-{args.run_id}.json" if args.run_id else default_report(reports, data)
    output, previous = versioned_report(output.expanduser().absolute(), data)
    current_run = data["run"]
    output, data, done = continuation(output, data, models, previous, args.retry_load_failures)
    if done and current_run != data["run"]:
        print(f"Resuming {output} · started on Hancho {data['run']['hancho_revision'][:12]}")
    remote = weights.Remote(args.remote) if args.remote else None
    pending = queue(args, directory, models, data, done, remote)
    if args.retry_load_failures and not pending:
        print("No eligible failed loads to retry.")
        return
    if not pending and not done:
        if args.min_context:
            raise ValueError(f"No eligible GGUFs in this selection with at least {args.min_context:,} context tokens")
        raise ValueError(f"No matching GGUFs in {directory}. Pass a model folder or try "
                         f"mise eval --version={args.version}{' --smoke' if args.smoke else ''} --download --model qwen3.5-0.8b-q4_k_m")
    print(f"{mac['id']} · {mac['chip']} · {mac['memory_bytes'] / 2**30:g} GiB · "
          f"Hancho {current_run['hancho_revision'][:12]} · {data['test']['id']}")
    if args.context_rows:
        print(f"Independent checks · conversation recall, retrieval from {args.context_rows:,} parcel records, "
              "multi-step reasoning, information extraction, scheduling and debugging · 3 cases each")
    if fixed_config:
        print(f"Fixed configuration · {args.min_context:,} tokens · {args.kv_cache} KV · "
              f"{args.microbatch} microbatch · 512 logical batch · memory checks enabled")
    elif args.min_context:
        print(f"Required window · {args.min_context:,} tokens minimum · checked after loading")
    print(f"Models in {directory}")
    if args.retry_load_failures:
        print(f"{len(pending)} queued for retry")
    else:
        print(f"{len(pending)} queued, {len(done)} recorded, {len(data.get('not_run', []))} above RAM and absent")
    if remote or args.download:
        transfers = [(copy, download) for _, copy, download in pending if args.download or not download]
        sizes = [copy + download for copy, download in transfers]
        space = sum(sizes) if args.keep else max(sizes, default=0)
        if remote:
            print(f"Remote copies {sum(copy for copy, _ in transfers) / 2**30:.2f} GiB")
        downloads = sum(download for _, download in transfers)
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
    invalid = []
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
                trial = result(model, measure(folder, key, imported_file, data["test"],
                                              args.min_context, fixed_config))
        except weights.WeightError as error:
            print(f"{key} skipped. {error}", file=sys.stderr)
            invalid.append(key)
            continue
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
        validate_trial(data["test"], trial, args.min_context, fixed_config)
        if args.context_rows and current_run != data["run"]:
            trial["environment"] = {k: current_run[k] for k in sorted(BUILD_FIELDS) if k in current_run}
        data["results"].append(trial)
        if "not_run" in data:
            data["not_run"] = [r for r in data["not_run"] if r["model_id"] != key]
        save(output, data)
        if "scores" in trial:
            weights.progress(context_checks.describe(trial["scores"]))
            weights.progress(f"System swap · {trial['start_swap_bytes'] / 2**30:.2f} GiB at start · "
                             f"{trial['peak_swap_bytes'] / 2**30:.2f} GiB peak · "
                             f"{trial['swap_out_bytes'] / 2**20:.0f} MiB swapped out")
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
    totals = ", ".join(f"{n} {status}" for status, n in sorted(counts.items())) or "0 recorded"
    remaining = len(invalid) + len(failed) + len(interrupted)
    print(f"Report totals · {totals}" + (f" · {remaining} pending" if remaining else ""), flush=True)
    retries = []
    if invalid:
        retries.append("missing or invalid weights: " + ", ".join(invalid))
    if failed:
        retries.append("missing downloads: " + ", ".join(failed))
    if interrupted:
        retries.append("interrupted trials: " + ", ".join(interrupted))
    if retries:
        raise SystemExit("Repeat the command to retry " + " and ".join(retries))


def main(*, preflight=False):
    parser = argparse.ArgumentParser(prog="mise eval", description=__doc__)
    parser.add_argument("--version", required=True, help=f"Required eval version (currently {EVAL_VERSION})")
    parser.add_argument("--retry-load-failures", action="store_true", help="Retry only load errors and crashes in a new report")
    parser.add_argument("directory", nargs="?", type=Path, default=os.environ.get("HANCHO_MODELS_DIR") or "~/Models")
    parser.add_argument("--remote", help="Read weights from a Tailscale peer running mise eval-serve at host:/absolute/folder")
    parser.add_argument("--machine-id", type=public_id, help="Override the saved public alias for this Mac")
    parser.add_argument("--run-id", type=public_id, help="Use a separate run ID for a recheck")
    parser.add_argument("--output", type=Path, help="Write or resume a JSON report (default under dist/evals)")
    parser.add_argument("--shared", action="store_true", help="Include standalone pins from the locked catalog")
    parser.add_argument("--import-catalog", type=Path, help="Use a trusted catalog-v2.sqlite for standalone files")
    parser.add_argument("--model", action="append", help="Catalog ID (repeatable). Default: all installed pins")
    parser.add_argument("--skip-model", action="append", help="Leave this catalog ID out of the queue (repeatable)")
    suite = parser.add_mutually_exclusive_group()
    suite.add_argument("--smoke", action="store_true", help="Run only the single-turn addition check")
    suite.add_argument("--context-rows", type=int, default=64,
                       help=f"Use 64–{MAX_ROWS} parcel records for retrieval (default: 64)")
    parser.add_argument("--min-context", type=int, help=f"Require at least this many tokens (1–{MAX_CONTEXT}). Above 32768, request that window at load time.")
    parser.add_argument("--kv-cache", choices=("standard", "q8_0"),
                        help="Pin KV precision with --microbatch and an exact --min-context of at least 512.")
    parser.add_argument("--microbatch", type=int, choices=(128, 512),
                        help="Pin the physical batch with --kv-cache. The logical batch stays at 512.")
    parser.add_argument("--plan", action="store_true", help="Preview the queue and transfer size")
    parser.add_argument("--download", action="store_true", help="Stage missing weights one model at a time")
    parser.add_argument("--keep", action="store_true", help="Keep downloaded weights")
    args = parser.parse_args()
    expected = str(EVAL_VERSION)
    if args.version != expected:
        parser.error(f"Use mise eval --version={expected}{' --smoke' if args.smoke else ''} for the current suite. "
                     "A new version starts a separate report.")
    if args.smoke:
        args.context_rows = None
    elif not 64 <= args.context_rows <= MAX_ROWS:
        parser.error(f"--context-rows must be between 64 and {MAX_ROWS}")
    if args.min_context is not None and not 1 <= args.min_context <= MAX_CONTEXT:
        parser.error(f"--min-context must be between 1 and {MAX_CONTEXT}")
    args.min_context = args.min_context or 0
    if args.kv_cache or args.microbatch:
        if not (args.kv_cache and args.microbatch and args.min_context >= 512):
            parser.error("Fixed settings require --kv-cache, --microbatch and --min-context of at least 512")
    if args.keep and not (args.download or args.remote):
        parser.error("--keep requires --download or --remote")
    if args.download and not (args.shared or args.import_catalog):
        parser.error("--download requires --shared or --import-catalog")
    if preflight:
        return
    try:
        run(args)
    except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")
    except KeyboardInterrupt:
        parser.exit(130, "Interrupted. Repeat the command to resume completed trials.\n")


if __name__ == "__main__":
    # Unwind the host, sampler and staged weights even when the parent
    # shell terminates this process without sending Ctrl-C.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.default_int_handler)
    main()
