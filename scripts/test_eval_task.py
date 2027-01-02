"""Offline coverage for the mise eval entry point and its model staging."""

from contextlib import chdir, closing, nullcontext, redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import subprocess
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

    def probe(self, folder, key, imported_file, test=smoke.TEST, min_context=0, fixed_config=None):
        return dict(modelId=key, date="2026-12-30T12:00:00Z", status="load_error", loadNs=10,
                    memory=dict(samples=2, startAvailable=4, minAvailable=2, startFreeAndCached=3,
                                minFreeAndCached=1, peakPressure="normal"))

    def invoke(self, *args, version="1"):
        with patch("sys.argv", ["smoke", f"--version={version}", *map(str, args)]):
            smoke.main()

    def install(self, model):
        (self.models / model["file"]).write_text(model["file"])

    def test_auto_alias_resumes_across_builds_and_isolates_new_hardware(self):
        self.install(self.fast)
        self.invoke()
        [path] = Path("dist/evals/context").glob("*.json")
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
        self.assertEqual(self.measure.call_count, 2)
        self.chip = "Second chip"
        self.invoke("--model", "fast")
        runs = [json.loads(p.read_text()) for p in path.parent.glob("*.json")]
        self.assertEqual(len({r["run"]["id"] for r in runs}), 2)
        self.assertEqual({r["machine"]["id"] for r in runs if r["machine"]["chip"] == "First chip"}, {machine})
        [other] = [r for r in runs if r["machine"]["chip"] == "Second chip"]
        self.assertNotEqual(other["machine"]["id"], machine)
        self.assertEqual(path.read_bytes(), both)

    def test_legacy_report_continues_on_a_new_build_and_catalog(self):
        self.install(self.fast)
        self.invoke()
        [path] = Path("dist/evals/context").glob("*.json")
        original = json.loads(path.read_text())
        del original["run"]["eval_version"]
        header = original | {"results": [], "run": original["run"] | {"id": None}}
        legacy = path.with_name(f"{original['machine']['id']}-{smoke.fingerprint(header)}.json")
        path.unlink()
        smoke.save(legacy, original)
        before = legacy.read_bytes()
        self.revision = "b" * 40
        self.install(self.best)
        with patch.object(compare, "output", return_value=json.dumps(dict(version=8, models=[self.fast, self.best]))):
            self.invoke()
            self.invoke()
        self.assertEqual([call.args[1] for call in self.measure.call_args_list], ["fast", "best"])
        self.assertEqual(legacy.read_bytes(), before)
        [continuation] = legacy.parent.glob("*.v1.json")
        resumed = json.loads(continuation.read_text())
        self.assertNotEqual(resumed["run"]["id"], original["run"]["id"])
        self.assertEqual(resumed["run"]["eval_version"], 1)
        self.assertEqual(resumed["run"]["hancho_revision"], self.revision)
        self.assertEqual([r["model_id"] for r in resumed["results"]], ["best"])

    def test_retry_only_load_failures_preserves_legacy_and_all_attempts(self):
        self.install(self.fast)
        self.install(self.best)
        path = self.root / "old.json"
        args = ("--output", path, "--smoke")
        self.invoke(*args)
        prior = json.loads(path.read_text())
        del prior["run"]["eval_version"]
        prior["results"][0].update(status="memory", resource="pressure")
        smoke.save(path, prior)
        original = path.read_bytes()
        self.measure.reset_mock()
        retry = (*args, "--retry-load-failures")
        self.invoke(*retry, "--plan")
        self.measure.assert_not_called()
        self.assertFalse(list(self.root.glob("*.retry-*.json")))
        self.invoke(*retry)
        [first] = self.root.glob("*.retry-*.json")
        snapshot = first.read_bytes()
        self.assertEqual([r["model_id"] for r in json.loads(snapshot)["results"]], ["fast"])
        def loaded(*args):
            return self.probe(*args) | dict(status="memory", failure={"reason": "pressure"})
        self.measure.side_effect = loaded
        self.invoke(*retry)
        self.invoke(*retry)
        self.assertEqual([call.args[1] for call in self.measure.call_args_list], ["fast", "fast"])
        self.assertEqual(path.read_bytes(), original)
        self.assertEqual(first.read_bytes(), snapshot)
        self.assertEqual(len(list(self.root.glob("*.retry-*.json"))), 2)

    def test_version_required_before_first_run_plan_or_resume(self):
        with patch("sys.argv", ["smoke"]), self.assertRaises(SystemExit):
            smoke.main()
        for flags in ((), ("--plan",), ("--smoke",)):
            with self.assertRaises(SystemExit):
                self.invoke(*flags, version="99")
        self.assertFalse(Path("state").exists())
        self.assertFalse(Path("dist").exists())
        self.measure.assert_not_called()

    def test_changed_suite_requires_current_version_and_preserves_old_report(self):
        self.install(self.fast)
        self.invoke()
        [old] = Path("dist/evals/context").glob("*.json")
        original = old.read_bytes()
        with patch.object(smoke, "EVAL_VERSION", 3):
            self.invoke("--plan", version="3")
            with self.assertRaises(SystemExit):
                self.invoke(version="2")
            self.assertIn("mise eval --version=3", self.errors.getvalue())
            self.measure.assert_called_once()
            self.assertEqual(list(old.parent.glob("*.json")), [old])
            self.invoke(version="3")
            self.invoke(version="3")
            with self.assertRaises(SystemExit):
                self.invoke(version="2")
            self.assertEqual(self.measure.call_count, 2)
            [new] = [path for path in old.parent.glob("*.json") if path != old]
            self.assertEqual(json.loads(new.read_text())["run"]["eval_version"], 3)
            self.assertEqual(old.read_bytes(), original)

    def test_named_smoke_upgrade_keeps_a_distinct_resumable_run_id(self):
        self.install(self.fast)
        args = ("--smoke", "--output", "check.json", "--run-id", "named")
        self.invoke(*args)
        original = Path("check.json").read_bytes()
        with patch.object(smoke, "EVAL_VERSION", 2):
            with self.assertRaises(SystemExit):
                self.invoke(*args)
            self.invoke(*args, version="2")
            self.invoke(*args, version="2")
        self.assertEqual(self.measure.call_count, 2)
        self.assertEqual(Path("check.json").read_bytes(), original)
        updated = json.loads(Path("check.v2.json").read_text())
        self.assertNotEqual(updated["run"]["id"], "named")
        self.assertEqual(updated["run"]["eval_version"], 2)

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

    def test_context_reports_resume_separately_by_size_and_leave_addition_intact(self):
        self.install(self.best)
        self.invoke("--smoke")
        [path] = Path("dist/evals").glob("*.json")
        self.assertEqual(json.loads(path.read_text())["test"], smoke.TEST)
        original = path.read_bytes()
        self.invoke("--context-rows", 512, "--plan")
        self.assertIn("512 parcel records", self.log.getvalue())
        self.measure.assert_called_once()
        self.invoke()
        self.assertEqual(self.measure.call_args.args[3], smoke.context_test(64))
        self.invoke("--context-rows", 64)
        self.invoke("--context-rows", 512)
        self.invoke("--context-rows", 1024)
        self.assertEqual(self.measure.call_count, 4)
        tests = [json.loads(p.read_text())["test"] for p in path.parent.glob("context/*.json")]
        self.assertEqual(sorted(t["rows"] for t in tests), [64, 512, 1024])
        self.assertEqual(path.read_bytes(), original)
        with self.assertRaises(SystemExit):
            self.invoke("--smoke", "--context-rows", 64)
        for count in (0, 63, 32769):
            with self.assertRaises(SystemExit):
                self.invoke("--context-rows", count)

    def test_minimum_window_filters_before_copy_and_uses_its_own_resume_file(self):
        self.install(self.fast)
        catalog = dict(version=7, models=[dict(self.fast, context=32768), dict(self.best, context=8192)])
        with (patch.object(compare, "output", return_value=json.dumps(catalog)),
              patch.object(weights.Remote, "request") as request):
            args = ("--model", "fast", "--model", "best", "--min-context", 32768, "--remote", "mac:/Models")
            self.invoke(*args, "--plan")
            self.assertIn("1 queued", self.log.getvalue())
            self.assertIn("Skipping best", self.errors.getvalue())
            self.measure.assert_not_called()
            self.invoke(*args)
            self.invoke(*args)
            request.assert_not_called()
            self.assertEqual(self.measure.call_args.args[4], 32768)
            self.measure.assert_called_once()
            self.invoke("--model", "fast")
            self.assertEqual(self.measure.call_count, 2)
            self.assertEqual(len(list(Path("dist/evals/context").glob("*.json"))), 2)
            for value in (0, -1, 262145):
                with self.subTest(value=value), self.assertRaises(SystemExit):
                    self.invoke("--min-context", value)

    def test_large_context_selection_skips_short_pins_and_separates_reports(self):
        self.install(self.fast)
        catalog = dict(version=7, models=[dict(self.fast, context=262144), dict(self.best, context=32768)])
        with (patch.object(compare, "output", return_value=json.dumps(catalog)),
              patch.object(weights.Remote, "request") as request):
            for size in (65536, 131072, 262144):
                args = ("--min-context", size, "--context-rows", 8799, "--remote", "mac:/Models")
                self.invoke(*args)
                self.invoke(*args)
            self.assertEqual([c.args[4] for c in self.measure.call_args_list], [65536, 131072, 262144])
            self.assertEqual(len(list(Path("dist/evals/context").glob("*.json"))), 3)
            request.assert_not_called()

    def test_fixed_runs_stay_separate_even_when_load_fails_and_no_buffers_are_measured(self):
        self.install(self.fast)
        args = ("--min-context", 73728, "--context-rows", 4976)
        requested = [(mode, batch) for mode in ("standard", "q8_0") for batch in (128, 512)]
        for mode, batch in requested:
            for _ in range(2):
                self.invoke(*args, "--kv-cache", mode, "--microbatch", batch)
        self.invoke(*args)
        self.assertEqual(self.measure.call_count, 5)
        reports = list(Path("dist/evals/context").glob("*.json"))
        self.assertEqual(len(reports), 5)
        saved = {}
        for report in reports:
            if config := json.loads(report.read_text())["run"].get("fixed_config"):
                saved[config["kv_cache"], config["microbatch_tokens"]] = report
        self.assertCountEqual(saved, requested)
        named = saved["standard", 512]
        contents = named.read_bytes()
        for changes in ((), ("--kv-cache", "standard", "--microbatch", 128),
                        ("--kv-cache", "q8_0", "--microbatch", 512)):
            with self.assertRaises(SystemExit):
                self.invoke(*args, "--output", named, *changes)
        self.assertEqual(named.read_bytes(), contents)
        self.assertIn("Different --kv-cache or --microbatch", self.errors.getvalue())

    def test_incomplete_and_unsupported_fixed_settings_rejected_before_staging(self):
        self.install(self.fast)
        both = ("--kv-cache", "standard", "--microbatch", 128)
        for flags in (both, (*both, "--min-context", 511), ("--kv-cache", "q8_0", "--min-context", 4096),
                      ("--microbatch", 512, "--min-context", 4096),
                      ("--kv-cache", "q8_0", "--microbatch", 256, "--min-context", 4096),
                      ("--kv-cache", "auto", "--microbatch", 128, "--min-context", 4096)):
            with self.subTest(flags=flags), self.assertRaises(SystemExit) as error:
                self.invoke(*flags)
            self.assertEqual(error.exception.code, 2)
        self.measure.assert_not_called()

    def test_named_report_does_not_reuse_a_failed_load_at_a_different_minimum(self):
        self.install(self.fast)
        for option, flags in (("--run-id", ("retry",)), ("--output", ("trial.json", "--context-rows", 4430))):
            with self.subTest(option=option):
                args = ("--model", "fast", option, *flags)
                self.invoke(*args, "--min-context", 65536)
                if option == "--run-id":
                    [output] = Path("dist/evals/context").glob("*-retry.json")
                else:
                    output = Path("trial.json")
                original = output.read_bytes()
                self.assertEqual(json.loads(original)["results"][0]["status"], "load_error")
                attempts = self.measure.call_count
                self.invoke(*args, "--min-context", 65536)
                for changes in (("--min-context", 131072), ("--min-context", 32768), ()):
                    with self.assertRaises(SystemExit):
                        self.invoke(*args, *changes)
                self.assertIn("--min-context", self.errors.getvalue())
                self.assertEqual(self.measure.call_count, attempts)
                self.assertEqual(output.read_bytes(), original)
                self.assertEqual(json.loads(original)["run"]["min_context_tokens"], 65536)

    def test_download_plan_and_trials_use_complete_models_before_higher_scores(self):
        self.install(self.fast)
        with (patch.object(smoke, "add_imports"),
              patch.object(weights, "prepared", return_value=nullcontext(self.models)) as stage):
            args = ("--download", "--import-catalog", "catalog.sqlite")
            self.invoke(*args, "--plan")
            plan = self.log.getvalue()
            self.assertLess(plan.index("local "), plan.index("download "))
            stage.assert_not_called()
            self.invoke(*args)
            self.assertEqual([call.args[1] for call in self.measure.call_args_list], ["fast", "best"])

    def test_partial_model_needs_download_even_if_entry_file_is_installed(self):
        self.install(self.fast)
        self.install(self.best)
        last = part("last")
        split = dict(self.best, shards=[part("best"), last])
        pins = {"best": split, "fast": self.fast}
        args = SimpleNamespace(model=None, skip_model=None, min_context=0, download=False)
        self.assertEqual(smoke.queue(args, self.models, pins, {"run": {}}, set()), [(self.fast, 0, 0)])
        args.download = True
        self.assertEqual(smoke.queue(args, self.models, pins, {"run": {}}, set()),
                         [(self.fast, 0, 0), (split, 0, last["size"])])
        self.install(last)
        self.assertEqual(smoke.queue(args, self.models, pins, {"run": {}}, set()),
                         [(split, 0, 0), (self.fast, 0, 0)])

    def test_remote_plan_uses_local_then_remote_then_registry(self):
        self.install(self.fast)
        missing = pin("missing", 30)
        with (patch.object(compare, "output", return_value=json.dumps(
                dict(version=7, models=[self.fast, self.best, missing]))),
              patch.object(smoke, "add_imports"),
              patch.object(weights.Remote, "request", return_value="best.gguf\nfast.gguf\n") as request):
            args = ("--plan", "--remote", "tester@mac:/My Models")
            self.invoke(*args)
            self.assertIn("2 queued", self.log.getvalue())
            self.log.truncate(0)
            self.log.seek(0)
            self.invoke(*args, "--download", "--import-catalog", "catalog.sqlite")
            plan = self.log.getvalue()
            self.assertIn("3 queued", plan)
            self.assertLess(plan.index("local "), plan.index("remote "))
            self.assertLess(plan.index("remote "), plan.index("download "))
            self.assertEqual([call.args for call in request.call_args_list], [("list",)] * 2)
            self.measure.assert_not_called()

    def test_explicit_local_and_already_recorded_pins_do_not_need_a_live_peer(self):
        self.install(self.fast)
        args = ("--remote", "mac:/Models", "--model", "fast")
        with patch.object(weights.Remote, "request", side_effect=weights.DownloadError("offline")) as request:
            self.invoke(*args)
            (self.models / self.fast["file"]).unlink()
            self.invoke(*args)
            self.invoke(*args, "--plan")
            self.measure.assert_called_once()
            request.assert_not_called()

    def test_explicit_missing_model_remains_pending_until_installed(self):
        self.install(self.fast)
        args = ("--model", "fast", "--model", "best")
        with self.assertRaisesRegex(SystemExit, "missing or invalid weights: best"):
            self.invoke(*args)
        [path] = Path("dist/evals/context").glob("*.json")
        self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast"])
        self.install(self.best)
        self.invoke(*args)
        self.assertEqual([c.args[1] for c in self.measure.call_args_list], ["fast", "best"])

    def test_installed_files_go_directly_to_the_host(self):
        self.install(self.fast)
        (self.models / self.best["file"]).write_bytes(b"different weights")
        with patch.object(compare, "digest") as digest:
            self.invoke()
            digest.assert_not_called()
        self.assertCountEqual([c.args[1] for c in self.measure.call_args_list], ["fast", "best"])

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
        [retry] = Path("dist/evals/context").glob("*.json")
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
            [path] = Path("dist/evals/context").glob("*.json")
            self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast"])
            self.invoke("--shared", "--download")
            self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast", "best"])
            self.assertEqual([c.args[1]["id"] for c in stage.call_args_list], ["best", "fast", "best"])
            self.assertTrue(all(c.args[2] == locked for c in stage.call_args_list))

    def test_interrupted_load_continues_after_recovery_and_resumes_only_unfinished_trials(self):
        self.install(self.best)
        self.install(self.fast)
        self.measure.side_effect = [smoke.TrialInterrupted("Host quit during load (SIGKILL)"),
                                    self.probe(None, "fast", None), self.probe(None, "best", None)]
        samples = [json.dumps(dict(pressure=p)) for p in ("critical", "warning")]
        catalog = compare.output.return_value
        with (patch.object(compare, "output", side_effect=[catalog, *samples]),
              patch.object(smoke.time, "sleep") as sleep,
              self.assertRaisesRegex(SystemExit, "retry interrupted trials: best")):
            self.invoke()
        self.assertIn("SIGKILL", self.errors.getvalue())
        sleep.assert_called_once_with(1)
        [path] = Path("dist/evals/context").glob("*.json")
        self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast"])
        self.invoke()
        self.assertEqual([c.args[1] for c in self.measure.call_args_list], ["best", "fast", "best"])
        self.assertEqual([r["model_id"] for r in json.loads(path.read_text())["results"]], ["fast", "best"])

    def test_persistent_critical_pressure_stops_before_next_model(self):
        self.install(self.best)
        self.install(self.fast)
        self.measure.side_effect = smoke.TrialInterrupted("Pressure")
        with (patch.object(compare, "output", side_effect=[compare.output.return_value] +
                           [json.dumps(dict(pressure="critical"))] * 31),
              patch.object(smoke.time, "sleep"), self.assertRaises(SystemExit)):
            self.invoke()
        self.assertIn("still critical", self.errors.getvalue())
        self.measure.assert_called_once()
        self.assertFalse(list(Path("dist/evals/context").glob("*.json")))

    def test_interrupted_only_run_reports_zero_recorded_and_a_pending_retry(self):
        self.install(self.fast)
        self.measure.side_effect = smoke.TrialInterrupted("Loaded 28,416 tokens, need at least 32,768")
        with self.assertRaisesRegex(SystemExit, "retry interrupted trials: fast"):
            self.invoke("--min-context", 32768)
        self.assertIn("Report totals · 0 recorded · 1 pending", self.log.getvalue())
        self.assertFalse(list(Path("dist/evals/context").glob("*.json")))

    def test_skip_model_avoids_transfer_and_leaves_the_pin_pending(self):
        self.install(self.fast)
        with patch.object(weights.Remote, "request", return_value="best.gguf\n") as request:
            args = ("--remote", "mac:/Models", "--skip-model", "best")
            self.invoke(*args, "--plan")
            self.assertIn("1 queued", self.log.getvalue())
            self.assertNotIn("best", self.log.getvalue())
            self.invoke(*args)
            request.assert_not_called()
        self.install(self.best)
        self.invoke()
        self.assertEqual([c.args[1] for c in self.measure.call_args_list], ["fast", "best"])
        with self.assertRaises(SystemExit):
            self.invoke("--skip-model", "typo")
        self.assertIn("Unknown catalog IDs: typo", self.errors.getvalue())

    def test_full_queue_uses_this_macs_memory_and_skips_unavailable_registry_files(self):
        args = SimpleNamespace(model=None, skip_model=None, min_context=0, download=True)
        large = pin("large", 30) | dict(imported=True, points=30, size=2**31, source="ollama",
                                       disk_backed_weight_bytes=None)
        retired = dict(large, id="retired", size=1, status="unavailable")
        pins = {"large": large, "retired": retired, "best": self.best}
        data = self.report("mac", "trial", 7)
        data["run"]["import_catalog_version"] = 7
        self.assertEqual(smoke.queue(args, self.models, pins, data, set()), [(self.best, 0, self.best["size"])])
        self.assertEqual([r["model_id"] for r in data["not_run"]], ["large"])
        remote = SimpleNamespace(files={large["file"]})
        self.assertEqual(smoke.queue(args, self.models, pins, data, set(), remote)[0],
                         (large, large["size"], 0))
        self.assertEqual(data["not_run"], [])
        data["machine"]["memory_bytes"] = 2**32
        self.assertEqual(smoke.queue(args, self.models, pins, data, set()),
                         [(large, 0, large["size"]), (self.best, 0, self.best["size"])])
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

    def test_ollama_blob_name_reuses_matching_file_attribute(self):
        path = self.root / "one.gguf"
        info = path.stat()
        record = dict(size=info.st_size, mtime_ns=info.st_mtime_ns, sha256=self.first["sha256"])
        with (patch.object(subprocess, "check_output", return_value=json.dumps(record)),
              patch.object(compare, "digest", wraps=compare.digest) as digest):
            self.assertEqual(compare.source_digest(path), self.first["sha256"])
            digest.assert_not_called()
            os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns + 10**9))
            with self.assertRaisesRegex(ValueError, "hancho verify"):
                compare.source_digest(path)
            digest.assert_not_called()

    def test_rust_model_share_over_offline_sockets(self):
        source = self.root / "Remote Models"
        source.mkdir()
        (source / "two.gguf").write_bytes(b"two.gguf")
        (source / "large.gguf").write_bytes(bytes(range(256)) * 8193)
        (source / "folder.gguf").mkdir()
        (source / "notes.txt").write_bytes(b"two.gguf")
        private = self.root / "private.gguf"
        private.write_bytes(b"two.gguf")
        (source / "link.gguf").symlink_to(private)
        manifest = Path(weights.__file__).with_name("Cargo.toml")
        artifacts = subprocess.check_output(["cargo", "test", "--locked", "--manifest-path", manifest,
                                             "--no-run", "--message-format=json"], text=True)
        [binary] = [item["executable"] for item in map(json.loads, artifacts.splitlines())
                    if item.get("executable")]
        subprocess.run([binary], cwd=source, check=True)

    def test_remote_stages_a_shard_without_hashing_or_using_a_registry(self):
        source = self.root / "Remote Models"
        source.mkdir()
        shard = source / "two.gguf"
        shard.write_text(shard.name)

        def transfer(command, cwd, **kwargs):
            helper, action, path, host, *args = command
            self.assertEqual((helper.name, host, path), ("eval-remote", "mac", str(source)))
            if action == "list":
                self.assertEqual(args, [])
                return SimpleNamespace(returncode=0, stdout="two.gguf\n")
            self.assertEqual([action, *args], ["get", shard.name, "8"])
            (cwd / shard.name).write_bytes(shard.read_bytes())
            return SimpleNamespace(returncode=0, stdout="", stderr="Direct LAN (TLS)")

        with patch.object(subprocess, "run", side_effect=transfer):
            remote = weights.Remote(f"tester@mac:{source}")
            with weights.prepared(self.root, self.split, remote=remote) as folder:
                self.assertEqual((folder / shard.name).read_bytes(), shard.read_bytes())
            self.assertFalse(folder.exists())
            self.assertTrue(shard.exists())
            shard.write_text("new data")
            with (patch.object(compare, "digest") as digest,
                  weights.prepared(self.root, self.split, self.database, keep=True, remote=remote)):
                digest.assert_not_called()
            self.assertEqual((self.root / shard.name).read_text(), "new data")
            self.fetch.assert_not_called()

    def test_remote_disconnect_discards_partial_file(self):
        with patch.object(subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout="two.gguf\n")):
            remote = weights.Remote("mac:/models")
            self.assertEqual(remote.files, {"two.gguf"})

        def disconnect(command, cwd, **kwargs):
            (cwd / "two.gguf").write_bytes(b"partial")
            return SimpleNamespace(returncode=1, stderr="Connection reset")

        with (patch.object(subprocess, "run", side_effect=disconnect),
              self.assertRaisesRegex(weights.DownloadError, "Connection reset.*eval-serve"),
              weights.prepared(self.root, self.split, keep=True, remote=remote)):
            self.fail("Partial model reached inference")
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["catalog.sqlite", "one.gguf"])

    def test_remote_rejects_invalid_addresses(self):
        for address in ("-Fconfig:/models", "mac:relative", "mac:/models\n!false", 'mac:/models"'):
            with self.assertRaises(ValueError):
                weights.Remote(address)

    def test_staging_reuses_existing_shards_and_only_keeps_downloads_on_request(self):
        digest = self.enterContext(patch.object(compare, "digest", wraps=compare.digest))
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
        digest.assert_not_called()

    def test_interrupted_transfer_leaves_no_new_weights(self):
        self.fetch.side_effect = KeyboardInterrupt
        with self.assertRaises(KeyboardInterrupt), weights.prepared(self.root, self.split, self.database, keep=True):
            self.fail("Interrupted transfer reached inference")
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
