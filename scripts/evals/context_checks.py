"""Controlled chat histories and exact-match scores for the local context checks."""

import random

SKILLS = ("conversation_recall", "context_retrieval", "multi_step_reasoning",
          "information_extraction", "scheduling", "debugging")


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
    checks.extend([
        case("information_extraction", "shipping-update", "B-715|94107",
             "Order B-715 was going to ZIP 94103. The customer just confirmed the new ZIP is 94107. "
             "Leave order B-716 at 94103. For the changed shipment reply only with order ID|new ZIP, no spaces."),
        case("information_extraction", "meeting-notes", "Ravi|2027-03-12",
             "Notes from March 8, 2027: Mei will draft the FAQ by March 10. Ravi owns the launch checklist, "
             "due March 12. Mei will review it March 15. Extract the checklist owner and due date. "
             "Reply only as Name|YYYY-MM-DD, no spaces."),
        case("information_extraction", "invoice-import", "INV-81|125.50",
             "Billing export: INV-80 paid $200.00. INV-81 outstanding $125.50. INV-82 void $310.00. "
             "Return the unpaid, non-void invoice as ID|amount with two decimal places, no currency sign or spaces."),
        case("scheduling", "team-sync", "10:45",
             "Find the earliest 30-minute call. Jo is free 09:00–10:00 and 10:30–12:00. "
             "Lin is free 09:45–11:30 but has a 30-minute hold starting at 10:15. "
             "Reply only with the start time in HH:MM."),
        case("scheduling", "release-window", "14:20",
             "A release must finish by 16:00. Deployment takes 45 minutes, then verification takes 25 minutes, "
             "then reserve 30 minutes for rollback. What is the latest deployment start? Reply only in HH:MM."),
        case("scheduling", "timezone-handoff", "2027-01-09 01:30",
             "A support shift starts January 8, 2027 at 17:30 in UTC-08:00. Convert the start to UTC. "
             "Reply only as YYYY-MM-DD HH:MM using a 24-hour clock."),
        case("debugging", "pagination", "20,30,40",
             "Python pagination drops the last item: ids[offset:offset+size-1]. After fixing the exclusive "
             "end index to return a full page, which IDs appear for ids=[10, 20, 30, 40, 50], offset=1, size=3? "
             "Reply only with comma-separated IDs without spaces."),
        case("debugging", "sql-null", "IS NULL",
             "In PostgreSQL, SELECT id FROM jobs WHERE finished_at = NULL returns no rows. "
             "To find unfinished jobs, replace '= NULL' with which standard two-word predicate? "
             "Reply only with the two uppercase words separated by one space."),
        case("debugging", "retry-boundary", "attempts < 3",
             "This Python loop makes four calls instead of three: attempts = 0\nwhile attempts <= 3:\n"
             "    send()\n    attempts += 1\nChange only the comparison operator to a strict ordering so it makes "
             "exactly three calls. Reply only with the corrected condition, with one space on each side of the operator."),
    ])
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
