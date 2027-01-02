# /// script
# requires-python = ">=3.12"
# dependencies = ["jsonschema==4.26.0", "rfc3339-validator==0.1.4"]
# ///
"""Validate and import Hancho chat reports into both local checkouts."""

import argparse
from contextlib import closing, ExitStack
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile

if __package__:
    from .report_checks import unique_fields, validate_trial
else:
    from report_checks import unique_fields, validate_trial

ROOT = Path(__file__).resolve().parents[2]
EVALS = ROOT / "website/public/evals"
DATABASE = Path("Sources/ModelCatalog/catalog-v2.sqlite")
DATA = Path("catalog/data")
INDEX = "chat-runs.json"


def encode(value):
    return (json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode()


def read_reports(inputs, validator):
    reports = {}
    for source in inputs:
        if not source.exists():
            raise ValueError(f"Missing {source}. Pass a JSON report or the folder copied from dist/evals.")
        paths = [source]
        if source.is_dir():
            paths = sorted(p for p in source.glob("*.json") if not p.name.startswith(".")
                           and p.name not in (INDEX, "chat-checks.schema.json"))
        if not paths:
            raise ValueError(f"No chat reports in {source}")
        for path in paths:
            try:
                report = json.loads(path.read_bytes(), object_pairs_hook=unique_fields)
                error = next(validator.iter_errors(report), None)
                if error:
                    raise ValueError(f"Invalid chat report at {error.json_path} ({error.validator})")
                run = report["run"]
                key = run["id"]
                if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", key) or key + ".json" == INDEX:
                    raise ValueError("Invalid or reserved run ID")
                if run["machine_id"] != report["machine"]["id"] or run["test_id"] != report["test"]["id"]:
                    raise ValueError("Inconsistent machine or test reference")
                for row in report["results"]:
                    try:
                        validate_trial(report["test"], row, run.get("min_context_tokens", 0), run.get("fixed_config"))
                    except ValueError as error:
                        raise ValueError(f"Invalid trial for {row['model_id']}: {error}") from error
                if key in reports and reports[key] != report:
                    raise ValueError(f"Different input files claim run {key}")
                reports[key] = report
            except ValueError as error:
                raise ValueError(f"{path}: {error}") from error
    return reports


def entry(report):
    run, mac = report["run"], report["machine"]
    started = min(datetime.fromisoformat(row["tested_at"]) for row in report["results"])
    return dict(id=run["id"], machine_id=mac["id"], chip=mac["chip"], memory_bytes=mac["memory_bytes"],
                test_id=run["test_id"], hancho_revision=run["hancho_revision"],
                date=started.astimezone(timezone.utc).date().isoformat())


def check_extension(previous, report):
    """A resumed sweep can add results and replace size exclusions with actual trials."""
    key = report["run"]["id"]
    if not isinstance(previous, dict) or any(previous.get(field) != report[field]
                                             for field in ("schema_version", "machine", "test", "run")):
        raise ValueError(f"Conflicting report metadata for {key}")
    measured = {row["model_id"]: row for row in report["results"]}
    excluded = {row["model_id"]: row for row in report.get("not_run", [])}
    for row in previous["results"]:
        if measured.get(row["model_id"]) != row:
            raise ValueError(f"Missing or changed result for {key} / {row['model_id']}")
    for row in previous.get("not_run", []):
        if row["model_id"] not in measured and excluded.get(row["model_id"]) != row:
            raise ValueError(f"Missing or changed exclusion for {key} / {row['model_id']}")


def current(path):
    if path.is_symlink():
        raise ValueError(f"Refusing to replace a symbolic link at {path}")
    return path.read_bytes() if path.exists() else None


def stage_evals(directory, reports, before):
    index = directory / INDEX
    before[index] = current(index)
    overview = json.loads(before[index])
    if overview["schema_version"] != 1:
        raise ValueError("Unsupported evals index")
    entries = {item["id"]: item for item in overview["runs"]}
    rechecks = [key for item in overview["runs"] for key in item.get("rechecks", [])]
    if len(set(entries).union(rechecks)) != len(overview["runs"]) + len(rechecks):
        raise ValueError("Conflicting run IDs in the evals index")
    changes = {}
    for key, report in sorted(reports.items()):
        path = directory / f"{key}.json"
        before[path] = current(path)
        if before[path] is not None:
            prior = json.loads(before[path])
            if prior != report:
                check_extension(prior, report)
                changes[path] = encode(report)
        else:
            changes[path] = encode(report)
        if key in rechecks:
            continue
        summary = entry(report)
        if key in entries:
            if any(entries[key][field] != value for field, value in summary.items()):
                raise ValueError(f"Conflicting evals index entry for {key}")
        else:
            overview["runs"].append(summary)
    if len(overview["runs"]) > len(entries):
        changes[index] = encode(overview)
    return changes


def check_snapshot(builder, root):
    check = subprocess.run(["node", builder, "--check", root / DATA, root / DATABASE],
                           capture_output=True, text=True)
    if check.returncode:
        raise ValueError(f"Catalog verification failed. {check.stderr.strip()}")


def stage_catalog(catalog, reports, before, importer):
    """Run the catalog's own importer and SQLite checks against a private copy."""
    builder = catalog / "scripts/database.mjs"
    with tempfile.TemporaryDirectory(prefix="hancho-import-") as tmp:
        stage = Path(tmp)
        (stage / DATA).mkdir(parents=True)
        (stage / DATABASE).parent.mkdir(parents=True)
        paths = [*sorted((catalog / DATA).glob("*.jsonl")), catalog / DATABASE]
        for path in paths:
            before[path] = current(path)
            (stage / path.relative_to(catalog)).write_bytes(before[path])
        check_snapshot(builder, stage)
        # Hancho keeps the requested settings. The shared catalog stores
        # the measured window, microbatch and cache for each trial.
        batches = []
        for report in reports.values():
            run = report["run"].copy()
            run.pop("eval_version", None)
            run.pop("min_context_tokens", None)
            run.pop("fixed_config", None)
            batches.append(report | {"run": run})
        importer(batches, data=stage / DATA)
        check_snapshot(builder, stage)
        with closing(sqlite3.connect((stage / DATABASE).as_uri() + "?mode=ro", uri=True)) as db:
            for key, report in reports.items():
                for table, field in (("chat_test_results", "results"), ("chat_test_exclusions", "not_run")):
                    rows = db.execute(f"SELECT model_id FROM {table} WHERE run_id=?", (key,))
                    if {row[0] for row in rows} != {r["model_id"] for r in report.get(field, [])}:
                        raise ValueError(f"Report {key} does not match the full set of {table} in the catalog")
        changes = {}
        for path in paths:
            value = (stage / path.relative_to(catalog)).read_bytes()
            if before[path] != value:
                changes[path] = value
        return changes


def install(before, changes):
    # Prepare replacements and backups on each destination filesystem before
    # touching either checkout. Rollback then needs no additional file writes.
    with ExitStack() as cleanup:
        staged = {}
        for path, content in changes.items():
            tmp = Path(cleanup.enter_context(tempfile.TemporaryDirectory(dir=path.parent)))
            (tmp / "new").write_bytes(content)
            if before[path] is not None:
                (tmp / "old").write_bytes(before[path])
            staged[path] = tmp
        for path, original in before.items():
            if current(path) != original:
                raise ValueError(f"{path} changed during import. Rerun the command.")
        with ExitStack() as rollback:
            for path, tmp in staged.items():
                (tmp / "new").replace(path)
                if before[path] is None:
                    rollback.callback(path.unlink, missing_ok=True)
                else:
                    rollback.callback((tmp / "old").replace, path)
            rollback.pop_all()


def main():
    from jsonschema import Draft202012Validator

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="*", type=Path, default=[ROOT / "dist/evals"])
    parser.add_argument("--catalog-dir", type=Path,
                        default=os.environ.get("HANCHO_CATALOG_DIR") or ROOT.parent / "model-catalog")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    catalog = args.catalog_dir.expanduser().resolve()
    schema = json.loads((EVALS / "chat-checks.schema.json").read_text())
    validator = Draft202012Validator(schema, format_checker=Draft202012Validator.FORMAT_CHECKER)
    reports = read_reports([path.expanduser() for path in args.reports], validator)
    if not all((catalog / path).is_file() for path in
               ("scripts/import_hancho.py", "scripts/database.mjs", DATA / "catalog.jsonl", DATABASE)):
        parser.error(f"Missing model-catalog checkout with Hancho import support at {catalog}. "
                     "Use --catalog-dir /path/to/model-catalog.")
    sys.path.insert(0, str(catalog))
    from scripts.import_hancho import import_reports

    before = {}
    site = stage_evals(EVALS, reports, before)
    shared = stage_catalog(catalog, reports, before, import_reports)
    for key, report in reports.items():
        count = len(report["results"])
        print(f"{key} · {report['machine']['id']} · {count} trial{'s' if count != 1 else ''} · "
              f"{len(report.get('not_run', []))} screened by size")
    if not site and not shared:
        print("Both checkouts already contain these results.")
        return
    if not args.dry_run:
        install(before, shared | site)
    print("Preview only. No files changed." if args.dry_run else "Imported locally. Review both checkouts before publishing.")
    for root, changes in ((ROOT, site), (catalog, shared)):
        print(f"{root} · {len(changes)} changed file{'s' if len(changes) != 1 else ''}")
        for path in changes:
            print(f"  {path.relative_to(root)}")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, TypeError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        raise SystemExit(f"Import failed. {error}") from error
