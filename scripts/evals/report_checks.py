"""Check trial consistency before saving or resuming an eval. No model or schema dependency."""

from datetime import datetime
import json
import signal

if __package__:
    from .context_checks import completion, scores, verdict
else:
    from context_checks import completion, scores, verdict

CRASH_SIGNALS = (signal.SIGABRT, signal.SIGBUS, signal.SIGFPE, signal.SIGILL, signal.SIGSEGV, signal.SIGTRAP)


def unique_fields(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("Duplicate JSON field")
    return obj


def validate_counts(row, *keys, minimum=0):
    for key in keys:
        if type(row.get(key)) is not int or row[key] < minimum:
            raise ValueError(f"Missing or invalid {key}")


def validate_trial(test, row, min_context=0, fixed_config=None):
    status = row.get("status")
    stamp = row.get("tested_at")
    if not isinstance(stamp, str) or datetime.fromisoformat(stamp).tzinfo is None:
        raise ValueError("Invalid trial time")
    if status in ("memory", "load_error", "load_crash"):
        if any(k in row for k in ("cases", "scores", "answer", "context_tokens", "reply_ns", "output_tokens",
                                  "kv_cache", "microbatch_tokens")):
            raise ValueError("Unexpected measurements after a failed load")
    if status == "load_crash":
        if row.get("crash_signal") not in tuple(s.name for s in CRASH_SIGNALS):
            raise ValueError("Invalid crash signal")
        return
    validate_counts(row, "load_ns", minimum=1)
    validate_counts(row, "memory_samples", minimum=2)
    if row.get("peak_pressure") not in ("normal", "warning"):
        raise ValueError("Invalid memory pressure")
    for metric in ("available_bytes", "free_cached_bytes"):
        start, low = f"start_{metric}", f"min_{metric}"
        validate_counts(row, start, low)
        if row[low] > row[start]:
            raise ValueError(f"Invalid {low}")
    if status == "load_error":
        return
    if status == "memory":
        if row.get("resource") not in ("system", "metal", "pressure"):
            raise ValueError("Unknown memory limit")
        if row["resource"] != "pressure":
            validate_counts(row, "attempted_context_tokens", "required_system_bytes", "required_metal_bytes", minimum=1)
            validate_counts(row, "system_limit_bytes", "metal_limit_bytes")
            if fixed_config and row["attempted_context_tokens"] != min_context:
                raise ValueError("Attempted window disagrees with the fixed configuration")
        return
    validate_counts(row, "context_tokens", "microbatch_tokens", "weight_bytes", minimum=1)
    if row["context_tokens"] < min_context:
        raise ValueError(f"Loaded window is below the requested {min_context:,} tokens")
    validate_counts(row, "context_bytes", "compute_bytes", "mapped_bytes")
    if row.get("kv_cache") not in ("q8_0", "standard") or type(row.get("pageable")) is not bool:
        raise ValueError("Unknown buffer configuration")
    if fixed_config and (row["context_tokens"] != min_context or row["kv_cache"] != fixed_config["kv_cache"]
                         or row["microbatch_tokens"] != fixed_config["microbatch_tokens"]):
        raise ValueError("Measured settings disagree with the fixed configuration")
    if "cases" in test:
        counters = ("start_swap_bytes", "end_swap_bytes", "peak_swap_bytes", "swap_in_bytes", "swap_out_bytes")
        if any(k in row for k in counters):
            validate_counts(row, *counters)
            if row["peak_swap_bytes"] < max(row["start_swap_bytes"], row["end_swap_bytes"]):
                raise ValueError("Invalid peak swap usage")
        validate_cases(test, row)
    else:
        if status == "context_limit" or "scores" in row or "cases" in row:
            raise ValueError("Unexpected context result for the single-turn check")
        validate_reply(row, test["expected"], test["max_tokens"], row["context_tokens"])


def validate_cases(test, record):
    """A partial score still requires an outcome for each case."""
    items = record.get("cases")
    if not isinstance(items, list) or len(items) != len(test["cases"]):
        raise ValueError("Missing or extra context cases")
    pending = {c["id"]: c for c in test["cases"]}
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("id"), str):
            raise ValueError("Missing context case ID")
        check = pending.pop(item["id"], None)
        if not check or item.get("skill") != check["skill"]:
            raise ValueError("Duplicate, unknown or mislabelled context case")
        validate_reply(item, check["expected"], test["max_tokens"], record["context_tokens"])
    summary = scores(items)
    # Plain dict equality treats a boolean as a valid count of zero or one.
    if (json.dumps(record.get("scores"), sort_keys=True) != json.dumps(summary, sort_keys=True)
            or record.get("status") != completion(summary)):
        raise ValueError("Context scores disagree with recorded cases")


def validate_reply(item, expected, limit, window):
    status = item.get("status")
    if status != "context_limit" and "required_tokens" in item:
        raise ValueError("Unexpected context limit")
    if status in ("generation_error", "context_limit"):
        if any(key in item for key in ("answer", "input_tokens", "output_tokens", "ttft_ns", "reply_ns")):
            raise ValueError("Unexpected reply for an unscored case")
        required = item.get("required_tokens")
        if status == "context_limit" and not (type(required) is int and required > window):
            raise ValueError("Invalid context limit")
        return
    text = item.get("answer")
    if not isinstance(text, str):
        raise ValueError("Missing answer")
    if status != "truncated" and status != verdict(text, expected):
        raise ValueError("Verdict disagrees with recorded answer")
    prompt, output = item.get("input_tokens"), item.get("output_tokens")
    if (type(prompt) is not int or type(output) is not int or prompt < 1
            or not (int(bool(text)) <= output <= limit) or prompt + output > window):
        raise ValueError("Invalid reply token counts")
    first, duration = item.get("ttft_ns"), item.get("reply_ns")
    if (type(duration) is not int or duration <= 0 or "ttft_ns" not in item
            or (text and not (type(first) is int and 0 < first <= duration))
            or (not text and first is not None)):
        raise ValueError("Invalid reply timing")
