"""Controlled chat histories and exact-match scores for the local context checks."""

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


def verdict(reply, expected):
    if not reply.strip():
        return "empty"
    return "pass" if reply.strip() == expected else "mismatch"


def matched_parcel(check, reply):
    """Explain an exact but misplaced code using the directory actually sent."""
    if check["skill"] != "context_retrieval" or reply["status"] != "mismatch":
        return None
    for line in check["messages"][0]["content"].splitlines()[2:]:
        parcel, _, code = line.partition(" | ")
        if code == reply["reply"]:
            return parcel
    return None


def describe(summary):
    parts = []
    for skill, counts in summary.items():
        correct, scored, total = counts["correct"], counts["scored"], counts["total"]
        score = f"{correct}/{scored}" if scored else "n/a"
        if scored < total:
            score += f" ({total - scored} unscored)"
        parts.append(f"{skill.replace('_', ' ')} {score}")
    return " · ".join(parts)
