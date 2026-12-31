"""Controlled chat histories and exact-match scores for the local context checks."""

import json
import random

SKILLS = ("conversation_recall", "context_retrieval", "multi_step_reasoning")


def case(skill, name, expected, *turns):
    # Each case is a complete, independent dialogue ending with one scored user request.
    messages = [dict(role="assistant" if i % 2 else "user", content=text) for i, text in enumerate(turns)]
    return dict(skill=skill, id=name, messages=messages, expected=expected)


def cases(rows):
    checks = []
    for i, code in enumerate(("738196", "256074", "581923"), 1):
        checks.append(case("conversation_recall", f"recall-{i}", code,
                           "Choose a six-digit reference number. Reply with just the digits.", code,
                           "What is 17 + 25? Reply with only the number.", "42",
                           "What reference number did you give in your first reply? Reply with only the six digits."))

    codes = random.Random(1729).sample(range(100000, 1000000), rows)
    manifest = "\n".join(f"Parcel {i} | {code}" for i, code in enumerate(codes, 1))
    for position, target in (("early", rows // 10), ("middle", rows // 2 + 1), ("late", rows - rows // 10)):
        checks.append(case("context_retrieval", f"lookup-{position}", str(codes[target - 1]),
                           f"Here is the parcel directory.\nParcel number | code\n{manifest}", "Ready.",
                           f"What is the code for parcel {target}? Reply with only the six digits."))

    # Keep both hops short and invariant across context sizes. Rotate the correct entry.
    for i, (parcel, code) in enumerate(((42, "840957"), (17, "915063"), (35, "608142")), 1):
        checks.append(case("multi_step_reasoning", f"join-{i}", code,
                           "Which parcel belongs to Mira?", f"Parcel {parcel}.",
                           "Parcel 17 has code 915063. Parcel 35 has code 608142. Parcel 42 has code 840957.",
                           "Understood.",
                           "What is the code for Mira's parcel? Reply with only the six digits."))
    return checks


def scores(results):
    summary = {}
    for skill in SKILLS:
        outcomes = [item["status"] for item in results if item["skill"] == skill]
        correct = outcomes.count("pass")
        scored = sum(status in ("pass", "mismatch", "truncated", "empty") for status in outcomes)
        summary[skill] = dict(correct=correct, scored=scored, total=len(outcomes),
                              accuracy=correct / scored if scored else None)
    return summary


def completion(summary):
    return "complete" if all(s["scored"] == s["total"] for s in summary.values()) else "partial"


def validate(test, record):
    """Never resume a partial or altered set of cases as a measured model."""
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


def verdict(reply, expected):
    if not reply.strip():
        return "empty"
    return "pass" if reply.strip() == expected else "mismatch"


def describe(summary):
    parts = []
    for skill, counts in summary.items():
        correct, scored, total = counts["correct"], counts["scored"], counts["total"]
        score = f"{correct}/{scored}" if scored else "n/a"
        if scored < total:
            score += f" ({total - scored} unscored)"
        parts.append(f"{skill.replace('_', ' ')} {score}")
    return " · ".join(parts)
