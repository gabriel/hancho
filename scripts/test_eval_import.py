"""Exercise import safety without requiring a sibling checkout or model weights."""

from contextlib import closing
from copy import deepcopy
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import Mock, patch

from evals import import_reports as imports


class ImportTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.source = self.root / "Other Mac"
        self.source.mkdir()
        self.evals = self.root / "evals"
        self.evals.mkdir()
        self.index = self.evals / imports.INDEX
        self.index.write_bytes(imports.encode(dict(schema_version=1, runs=[])))
        report = json.loads((imports.EVALS / "20261230-hancho-mac-01.json").read_bytes())
        report["run"]["id"] = "second-run"
        report["run"]["machine_id"] = report["machine"]["id"] = "second-mac"
        report["results"] = report["results"][:2]
        report["not_run"] = report["not_run"][:1]
        self.report = report
        self.input = self.source / "renamed report.json"
        self.input.write_bytes(imports.encode(report))
        self.output = self.evals / "second-run.json"
        # Isolate file handling from the CLI's JSON Schema dependency.
        self.validator = Mock()
        self.validator.iter_errors.side_effect = lambda report: iter(())

    def stage(self, report):
        before = {}
        changes = imports.stage_evals(self.evals, {"second-run": report}, before)
        return before, changes

    def test_inputs_are_deduplicated_and_destination_uses_run_id(self):
        for ignore in (imports.INDEX, "chat-checks.schema.json", ".partial.json", "log.txt"):
            (self.source / ignore).write_text("not a report")
        reports = imports.read_reports([self.source, self.input], self.validator)
        self.assertEqual(reports, {"second-run": self.report})
        before, changes = self.stage(reports["second-run"])
        self.assertEqual(set(changes), {self.index, self.output})
        self.assertFalse(self.output.exists())
        imports.install(before, changes)
        self.assertEqual(json.loads(self.output.read_bytes()), self.report)
        self.assertEqual(json.loads(self.index.read_bytes())["runs"], [imports.entry(self.report)])
        self.assertEqual(self.stage(self.report)[1], {})

    def test_rejects_ambiguous_or_unsafe_files(self):
        for field, value, message in [
            ("id", "../outside", "Invalid or reserved"),
            ("id", "chat-runs", "Invalid or reserved"),
            ("machine_id", "other", "Inconsistent"),
            ("test_id", "other", "Inconsistent"),
            ("macos", "other", "Different input"),
        ]:
            changed = deepcopy(self.report)
            changed["run"][field] = value
            path = self.source / "second.json"
            path.write_bytes(imports.encode(changed))
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, message):
                imports.read_reports([self.source], self.validator)
        self.input.write_text('{"id":"one","id":"two"}')
        with self.assertRaisesRegex(ValueError, "Duplicate JSON field"):
            imports.read_reports([self.input], self.validator)
        with self.assertRaisesRegex(ValueError, "Missing"):
            imports.read_reports([self.source / "absent"], self.validator)

    def test_import_checks_the_claimed_verdict_before_staging_the_catalog(self):
        trial = self.report["results"][0]
        trial.update(status="pass", answer="43")
        self.input.write_bytes(imports.encode(self.report))
        with self.assertRaisesRegex(ValueError, f"{trial['model_id']}.*Verdict disagrees"):
            imports.read_reports([self.input], self.validator)
        self.assertFalse(self.output.exists())

    def test_import_checks_the_requested_context_before_staging_the_catalog(self):
        self.report["run"]["min_context_tokens"] = 65536
        self.input.write_bytes(imports.encode(self.report))
        with self.assertRaisesRegex(ValueError, "below.*65,536"):
            imports.read_reports([self.input], self.validator)
        self.report["run"]["min_context_tokens"] = 32768
        self.input.write_bytes(imports.encode(self.report))
        self.assertEqual(imports.read_reports([self.input], self.validator)["second-run"], self.report)

    def test_import_requires_every_loaded_model_to_match_the_fixed_settings(self):
        self.report["run"].update(min_context_tokens=32768,
                                  fixed_config=dict(kv_cache="q8_0", microbatch_tokens=512))
        self.input.write_bytes(imports.encode(self.report))
        with self.assertRaisesRegex(ValueError, "fixed configuration"):
            imports.read_reports([self.input], self.validator)
        self.report["results"] = self.report["results"][:1]
        self.input.write_bytes(imports.encode(self.report))
        self.assertEqual(imports.read_reports([self.input], self.validator)["second-run"], self.report)

    def test_append_and_replace_a_size_exclusion_without_rewriting_previous_trials(self):
        original = deepcopy(self.report)
        original["results"].pop()
        imports.install(*self.stage(original))
        imports.install(*self.stage(self.report))
        with self.assertRaisesRegex(ValueError, "Missing or changed result"):
            self.stage(original)
        changed = deepcopy(self.report)
        changed["results"][0]["tested_at"] = "2026-12-31T00:00:00Z"
        with self.assertRaisesRegex(ValueError, "Missing or changed result"):
            self.stage(changed)
        changed = deepcopy(self.report)
        changed["machine"]["chip"] = "Other chip"
        with self.assertRaisesRegex(ValueError, "Conflicting report metadata"):
            self.stage(changed)
        resumed = deepcopy(self.report)
        exclusion = resumed["not_run"].pop()
        with self.assertRaisesRegex(ValueError, "Missing or changed exclusion"):
            self.stage(resumed)
        resumed["results"].append(dict(model_id=exclusion["model_id"], tested_at="2026-12-31T00:00:00Z"))
        self.assertEqual(set(self.stage(resumed)[1]), {self.output})

    def test_existing_rechecks_keep_their_group_and_conflicting_index_entries_fail(self):
        entry = imports.entry(self.report)
        group = entry | {"id": "first-run", "rechecks": ["second-run"]}
        self.index.write_bytes(imports.encode(dict(schema_version=1, runs=[group])))
        self.assertEqual(set(self.stage(self.report)[1]), {self.output})
        self.index.write_bytes(imports.encode(dict(schema_version=1, runs=[entry | {"chip": "Other chip"}])))
        with self.assertRaisesRegex(ValueError, "Conflicting evals index"):
            self.stage(self.report)
        self.index.write_bytes(imports.encode(dict(schema_version=1, runs=[group, entry])))
        with self.assertRaisesRegex(ValueError, "Conflicting run IDs"):
            self.stage(self.report)

    def test_intervening_changes_and_symlinks_are_never_overwritten(self):
        before, changes = self.stage(self.report)
        self.index.write_text("local edit")
        with self.assertRaisesRegex(ValueError, "changed during import"):
            imports.install(before, changes)
        self.assertEqual(self.index.read_text(), "local edit")
        self.assertFalse(self.output.exists())
        self.index.unlink()
        self.index.symlink_to(self.input)
        with self.assertRaisesRegex(ValueError, "symbolic link"):
            self.stage(self.report)

    def test_catalog_must_contain_every_trial_and_exclusion_before_install(self):
        catalog = self.root / "catalog"
        db = catalog / imports.DATABASE
        db.parent.mkdir(parents=True)
        data = catalog / imports.DATA
        data.mkdir(parents=True)
        with closing(sqlite3.connect(db)) as conn:
            conn.executescript("CREATE TABLE chat_test_results(run_id, model_id);"
                               "CREATE TABLE chat_test_exclusions(run_id, model_id);")
        original = db.read_bytes()

        def importer(reports, data):
            self.assertNotEqual(data, catalog / imports.DATA)
            [report] = reports
            self.assertNotIn("min_context_tokens", report["run"])
            self.assertNotIn("fixed_config", report["run"])
            with closing(sqlite3.connect(data.parents[1] / imports.DATABASE)) as conn:
                for table, field in (("chat_test_results", "results"), ("chat_test_exclusions", "not_run")):
                    conn.executemany(f"INSERT INTO {table} VALUES (?, ?)",
                                     [(report["run"]["id"], row["model_id"]) for row in report[field]])
                conn.commit()

        self.report["run"].update(min_context_tokens=32768,
                                  fixed_config=dict(kv_cache="q8_0", microbatch_tokens=512))
        self.report["results"] = self.report["results"][:1]
        reports = {"second-run": self.report}
        before = {}
        with patch.object(imports, "check_snapshot") as check:
            with self.assertRaisesRegex(ValueError, "full set of chat_test_results"):
                imports.stage_catalog(catalog, reports, before, lambda *args, **kwargs: None)
            check.reset_mock()
            updates = imports.stage_catalog(catalog, reports, before, importer)
            self.assertEqual(check.call_count, 2)
        self.assertEqual(db.read_bytes(), original)
        self.assertEqual(self.report["run"]["min_context_tokens"], 32768)
        self.assertEqual(set(updates), {db})
        self.assertNotEqual(updates[db], original)

    def test_failed_final_replace_restores_both_trees_including_new_files(self):
        before, changes = self.stage(self.report)
        other = self.root / "catalog"
        other.mkdir()
        db = other / "catalog.sqlite"
        db.write_bytes(b"original")
        before[db] = db.read_bytes()
        replace = Path.replace

        def fail_last(source, target):
            if target == self.index:
                raise OSError("write failed")
            return replace(source, target)

        with patch.object(Path, "replace", fail_last), self.assertRaisesRegex(OSError, "write failed"):
            imports.install(before, {db: b"new"} | changes)
        self.assertEqual({path: imports.current(path) for path in before}, before)
        self.assertEqual(list(self.evals.iterdir()), [self.index])
        self.assertEqual(list(other.iterdir()), [db])
