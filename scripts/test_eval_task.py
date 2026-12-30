"""Offline coverage for the mise eval entry point and its model staging."""

from contextlib import chdir, closing, nullcontext, redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from evals import compare, smoke, weights


def part(name):
    filename = name + ".gguf"
    return dict(file=filename, size=len(filename), sha256=hashlib.sha256(filename.encode()).hexdigest())


def pin(name, score):
    return part(name) | dict(id=name, display_name=name, repository="example/model", quantization="Q4",
                             model_specs=dict(catalog_score=dict(points=score)))


class EvalTaskTests(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(folder))
        self.root = Path.cwd()
        self.models = self.root / "My Models"
        self.models.mkdir()
        self.enterContext(patch.dict(os.environ, HANCHO_DATA_DIR=str(self.root / "state"),
                                     HANCHO_MODELS_DIR=str(self.models)))
        self.fast = pin("fast", 10)
        self.best = pin("best", 20)
        self.chip = "First chip"
        self.revision = "a" * 40
        self.enterContext(patch.object(compare, "output", return_value=json.dumps(
            dict(version=7, models=[self.fast, self.best]))))
        self.enterContext(patch.object(smoke, "report", self.report))
        self.measure = self.enterContext(patch.object(smoke, "measure", side_effect=self.probe))
        self.log = self.enterContext(redirect_stdout(io.StringIO()))
        self.errors = self.enterContext(redirect_stderr(io.StringIO()))

    def report(self, machine, run, version):
        return dict(machine=dict(id=machine, chip=self.chip, memory_bytes=2**30), test=smoke.TEST,
                    run=dict(id=run, machine_id=machine, hancho_revision=self.revision, catalog_version=version),
                    results=[])

    def probe(self, folder, key, imported_file):
        return dict(modelId=key, date="2026-12-30T12:00:00Z", status="load_error", loadNs=10,
                    memory=dict(samples=2, startAvailable=4, minAvailable=2, startFreeAndCached=3,
                                minFreeAndCached=1, peakPressure="normal"))

    def invoke(self, *args):
        with patch("sys.argv", ["smoke", *map(str, args)]):
            smoke.main()

    def install(self, model):
        (self.models / model["file"]).write_text(model["file"])

    def test_auto_alias_and_default_report_resume_across_batches_and_isolate_new_hardware_and_builds(self):
        self.install(self.fast)
        self.invoke()
        [path] = Path("dist/evals").glob("*.json")
        first = json.loads(path.read_text())
        machine = first["machine"]["id"]
        self.assertRegex(machine, "^mac-[0-9a-f]{16}$")
        self.assertEqual(first["run"]["machine_id"], machine)
        self.assertNotIn(str(self.root), path.read_text())
        self.install(self.best)
        self.invoke()
        both = path.read_bytes()
        self.invoke()
        self.assertEqual(both, path.read_bytes())
        self.assertEqual(json.loads(both)["run"], first["run"])
        self.assertEqual([call.args[1] for call in self.measure.call_args_list], ["fast", "best"])

        self.revision = "b" * 40
        self.invoke("--model", "best")
        self.chip = "Second chip"
        self.invoke("--model", "fast")
        runs = [json.loads(p.read_text()) for p in path.parent.glob("*.json")]
        self.assertEqual(len({r["run"]["id"] for r in runs}), 3)
        self.assertEqual({r["machine"]["id"] for r in runs if r["machine"]["chip"] == "First chip"}, {machine})
        [other] = [r for r in runs if r["machine"]["chip"] == "Second chip"]
        self.assertNotEqual(other["machine"]["id"], machine)
        self.assertEqual(path.read_bytes(), both)

    def test_plan_and_model_selection_do_not_start_trials_or_create_state(self):
        self.install(self.fast)
        self.install(self.best)
        self.invoke(self.models, "--plan", "--model", "fast", "--model", "best", "--model", "fast")
        self.assertLess(self.log.getvalue().index("best"), self.log.getvalue().index("fast"))
        self.assertIn("2 queued", self.log.getvalue())
        self.assertFalse(Path("dist").exists())
        self.assertFalse(Path("state").exists())
        self.measure.assert_not_called()
        with self.assertRaises(SystemExit):
            self.invoke("--model", "nonexistent")
        self.assertIn("nonexistent", self.errors.getvalue())

    def test_explicit_options_allow_a_recheck_and_reject_changed_identity(self):
        self.install(self.fast)
        path = self.root / "new reports" / "result.json"
        self.invoke("--output", path, "--machine-id", "known-mac")
        first = path.read_bytes()
        self.invoke("--output", path, "--machine-id", "known-mac")
        self.assertEqual(path.read_bytes(), first)
        with self.assertRaises(SystemExit):
            self.invoke("--output", path, "--machine-id", "different")
        self.assertEqual(path.read_bytes(), first)
        self.invoke("--machine-id", "known-mac", "--run-id", "retry")
        self.assertEqual(self.measure.call_count, 2)
        [retry] = Path("dist/evals").glob("*.json")
        self.assertEqual(json.loads(retry.read_text())["run"]["id"], "retry")
        self.assertFalse(Path("state").exists())

    def test_failed_transfer_is_retried_without_counting_it_as_a_model_failure(self):
        locked = self.root / "locked.sqlite"
        with (patch.object(weights, "locked_catalog", return_value=locked),
              patch.object(smoke, "add_imports") as supplement,
              patch.object(weights, "prepared", side_effect=[weights.DownloadError("network offline"),
                                                            nullcontext(self.models), nullcontext(self.models)]) as stage):
            self.invoke("--shared", "--download", "--plan")
            stage.assert_not_called()
            self.assertEqual(supplement.call_args.args[2], locked)
            with self.assertRaisesRegex(SystemExit, "retry missing downloads: best"):
                self.invoke("--shared", "--download")
            [path] = Path("dist/evals").glob("*.json")
            self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast"])
            self.invoke("--shared", "--download")
            self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast", "best"])
            self.assertEqual([c.args[1]["id"] for c in stage.call_args_list], ["best", "fast", "best"])
            self.assertTrue(all(c.args[2] == locked for c in stage.call_args_list))

    def test_full_queue_uses_this_macs_memory_and_skips_unavailable_registry_files(self):
        args = SimpleNamespace(model=None, download=True)
        large = pin("large", 30) | dict(imported=True, points=30, size=2**31, source="ollama",
                                       disk_backed_weight_bytes=None)
        retired = dict(large, id="retired", size=1, status="unavailable")
        pins = {"large": large, "retired": retired, "best": self.best}
        data = self.report("mac", "trial", 7)
        data["run"]["import_catalog_version"] = 7
        self.assertEqual(smoke.queue(args, self.models, pins, data, set()), [self.best])
        self.assertEqual([r["model_id"] for r in data["not_run"]], ["large"])
        data["machine"]["memory_bytes"] = 2**32
        self.assertEqual(smoke.queue(args, self.models, pins, data, set()), [large, self.best])
        self.assertEqual(data["not_run"], [])
        self.assertIn("retired", self.errors.getvalue())


class TransferTests(unittest.TestCase):
    @patch.object(weights.time, "sleep")
    def test_retries_missing_and_partial_responses_and_checks_the_actual_file_size(self, sleep):
        with tempfile.TemporaryDirectory() as tmp, redirect_stderr(io.StringIO()):
            target = Path(tmp) / "model.gguf"
            part = dict(size_bytes=4, url="https://huggingface.co/file")
            responses = iter([(35, b""), (18, b"GG"), (0, b"UF")])

            def transfer(command):
                self.assertIn("--continue-at", command)
                code, body = next(responses)
                if body:
                    with target.open("ab") as file:
                        file.write(body)
                return SimpleNamespace(returncode=code)

            with patch.object(weights.subprocess, "run", side_effect=transfer):
                weights.fetch(part, target)
            self.assertEqual(target.read_bytes(), b"GGUF")
            self.assertEqual(sleep.call_count, 2)
            target.unlink()
            with (patch.object(weights.subprocess, "run", return_value=SimpleNamespace(returncode=0)),
                  self.assertRaisesRegex(weights.DownloadError, "0 of 4 bytes")):
                weights.fetch(part, target)


class StagingTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.database = self.root / "catalog.sqlite"
        self.first, self.last = part("one"), part("two")
        self.split = dict(id="split", shards=[self.first, self.last])
        self.db = self.enterContext(closing(sqlite3.connect(self.database)))
        self.db.execute("CREATE TABLE download_files(model_id, ordinal, filename, size_bytes, sha256, url)")
        for index, piece in enumerate(self.split["shards"]):
            self.db.execute("INSERT INTO download_files VALUES('split',?,?,?,?,?)",
                            (index, piece["file"], piece["size"], piece["sha256"], "https://huggingface.co/file"))
        self.db.commit()
        (self.root / "one.gguf").write_text("one.gguf")
        self.fetch = self.enterContext(patch.object(weights, "fetch", side_effect=lambda row, p: p.write_text(p.name)))
        self.space = self.enterContext(patch.object(weights.shutil, "disk_usage", return_value=SimpleNamespace(free=2**32)))

    def test_staging_reuses_existing_shards_and_only_keeps_verified_downloads_on_request(self):
        before = (self.root / "one.gguf").stat().st_ino
        with weights.prepared(self.root, self.split, self.database) as folder:
            self.assertEqual(folder.parent, self.root)
            self.assertEqual((folder / "two.gguf").read_text(), "two.gguf")
            self.assertEqual((folder / "one.gguf").stat().st_ino, before)
        self.fetch.assert_called_once()
        self.assertFalse(folder.exists())
        self.assertFalse((self.root / "two.gguf").exists())
        with weights.prepared(self.root, self.split, self.database, keep=True):
            pass
        self.assertEqual((self.root / "one.gguf").stat().st_ino, before)
        self.assertEqual((self.root / "two.gguf").read_text(), "two.gguf")
        self.fetch.reset_mock()
        with weights.prepared(self.root, self.split, self.database) as folder:
            self.assertEqual(folder, self.root)
        self.fetch.assert_not_called()

    def test_failed_checksum_and_interruption_leave_no_new_weights(self):
        for failure, effect in [(ValueError, lambda row, p: p.write_bytes(b"bad")), (KeyboardInterrupt, KeyboardInterrupt)]:
            self.fetch.side_effect = effect
            with self.assertRaises(failure), weights.prepared(self.root, self.split, self.database, keep=True):
                self.fail("Unverified model reached inference")
            self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["catalog.sqlite", "one.gguf"])

    def test_keep_does_not_replace_a_concurrent_installation(self):
        other = self.root / "two.gguf"

        def download(row, target):
            target.write_text(row["filename"])
            other.write_text("existing user file")

        self.fetch.side_effect = download
        with self.assertRaises(FileExistsError), weights.prepared(self.root, self.split, self.database, keep=True):
            self.fail("Overwrote a file already on disk")
        self.assertEqual(other.read_text(), "existing user file")

    def test_no_transfer_on_low_space_untrusted_source_or_changed_manifest(self):
        self.space.return_value.free = 1
        with self.assertRaises(weights.DownloadError), weights.prepared(self.root, self.split, self.database):
            self.fail("Tried to use an unstaged model")
        self.space.return_value.free = 2**32
        for column, value in [("url", "file:///private/other"), ("filename", "../other.gguf")]:
            self.db.execute(f"UPDATE download_files SET {column}=? WHERE ordinal=1", (value,))
            self.db.commit()
            with self.assertRaises(ValueError), weights.prepared(self.root, self.split, self.database):
                self.fail("Invalid download was accepted")
        self.fetch.assert_not_called()
