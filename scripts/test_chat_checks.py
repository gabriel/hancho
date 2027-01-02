"""Small synthetic streams and manifests exercise the runner without opening a model."""

import copy
import io
import json
from pathlib import Path
import signal
import sqlite3
import tempfile
import time
import unittest
from contextlib import contextmanager
from http.client import IncompleteRead
from types import SimpleNamespace
from unittest.mock import patch

from evals import compare, context_checks, smoke, weights


def chunk(text="", **fields):
    return json.dumps(dict(model="tiny", message=dict(role="assistant", content=text), done=False) | fields)


def stop(reason="stop", **fields):
    return chunk(**(dict(done=True, done_reason=reason, prompt_eval_count=6, eval_count=2) | fields))


def measurements():
    return dict(tested_at="2026-12-30T12:00:00Z", load_ns=500, memory_samples=5, peak_pressure="normal",
                start_available_bytes=1000, min_available_bytes=500, start_free_cached_bytes=500,
                min_free_cached_bytes=200, context_tokens=4096, microbatch_tokens=512, kv_cache="q8_0",
                weight_bytes=150, context_bytes=250, compute_bytes=100, mapped_bytes=0, pageable=False)


class ChatCheckTests(unittest.TestCase):
    def test_native_abort_is_distinct_from_memory_monitor_or_watchdog_shutdown(self):
        pin = dict(id="tiny", display_name="Tiny", repository="example/tiny", quantization="Q8_0",
                   file="tiny.gguf", size=1, sha256="a" * 64)
        for code in [-signal.SIGABRT, -signal.SIGKILL, -signal.SIGTERM, 0, 1]:
            with self.subTest(code=code):
                host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO('1\n{"type":"loading"}\n'),
                                       wait=lambda timeout: code)
                row = dict(modelId=pin["id"], date="2026-12-30T12:00:00Z")
                if code == -signal.SIGABRT:
                    smoke.probe(host, Path("/models"), pin["id"], row)
                    self.assertEqual(smoke.result(pin, row), smoke.identity(pin) | dict(
                        status="load_crash", crash_signal="SIGABRT", tested_at=row["date"]))
                else:
                    detail = signal.Signals(-code).name if code < 0 else f"exit code {code}"
                    error = ValueError if code == -signal.SIGTERM else smoke.TrialInterrupted
                    with self.assertRaisesRegex(error, detail) as caught:
                        smoke.probe(host, Path("/models"), pin["id"], row)
                    self.assertIs(type(caught.exception), error)
                    self.assertNotIn("status", row)

    def test_monitor_and_watchdog_kills_preserve_the_cause(self):
        with tempfile.TemporaryDirectory() as tmp:
            host = Path(tmp) / "host"
            sampler = Path(tmp) / "sampler"
            host.write_text("#!/usr/bin/env python3\ninput()\nprint(1234, flush=True)\ninput()\ninput()\n")
            host.chmod(0o755)
            for action, error, reason in [
                ("print('{\"pressure\":\"critical\"}', flush=True)", smoke.TrialInterrupted, "critical"),
                ("raise SystemExit()", RuntimeError, "sampler quit"),
                ("print('bad', flush=True)", RuntimeError, "monitoring failed"),
                ("print('{\"pressure\":\"normal\"}', flush=True)", RuntimeError, "memory counters"),
                ("pass", smoke.TrialInterrupted, "watchdog"),
            ]:
                sampler.write_text("#!/usr/bin/env python3\nimport time\n"
                                   "print('{\"pressure\":\"normal\",\"freeAndCached\":123,\"available\":456}', flush=True)\n"
                                   f"{action}\ntime.sleep(10)\n")
                sampler.chmod(0o755)
                with (self.subTest(action=action), patch.object(smoke, "HOST", host),
                      patch.object(smoke, "SAMPLER", sampler), patch.object(smoke, "WATCHDOG_SECONDS", 1),
                      self.assertRaisesRegex(error, reason)):
                    smoke.measure(Path(tmp), "tiny")

    def test_exit_before_port_or_after_chat_has_a_reason_and_is_never_a_score(self):
        for code in (-signal.SIGKILL, -signal.SIGINT, -signal.SIGABRT, 3):
            reason = signal.Signals(-code).name if code < 0 else "exit code 3"
            expected = ValueError if code in (-signal.SIGINT, -signal.SIGABRT) else smoke.TrialInterrupted
            host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO(), wait=lambda timeout: code)
            row = {}
            with self.subTest(code=code), self.assertRaisesRegex(expected, f"startup .*{reason}") as caught:
                smoke.probe(host, Path("/models"), "tiny", row)
            self.assertIs(type(caught.exception), expected)
            self.assertEqual(row, {})

            @contextmanager
            def http(*args, **kwargs):
                yield [chunk("42"), stop()], smoke.clock()

            with (self.subTest(code=code), patch.object(compare, "http", http),
                  self.assertRaisesRegex(expected, f"generation .*{reason}") as caught):
                smoke.chat(host, 1, "key", "tiny", [], "42")
            self.assertIs(type(caught.exception), expected)

    def test_dropped_connection_requires_confirmed_host_exit_to_retry(self):
        def disconnect(host, directory, model_id, row, imported, test, begin, min_context, fixed_config):
            begin("lookup-late")
            if exited:
                host.kill()
            raise IncompleteRead(b"")

        with tempfile.TemporaryDirectory() as tmp:
            host = Path(tmp) / "host"
            sampler = Path(tmp) / "sampler"
            host.write_text("#!/usr/bin/env python3\ninput()\n")
            host.chmod(0o755)
            sampler.write_text("#!/usr/bin/env python3\nimport time\n"
                               "print('{\"pressure\":\"normal\",\"freeAndCached\":123,\"available\":456}', flush=True)\ntime.sleep(10)\n")
            sampler.chmod(0o755)
            for exited, kind in ((False, ValueError), (True, smoke.TrialInterrupted)):
                with (self.subTest(exited=exited), patch.object(smoke, "HOST", host),
                      patch.object(smoke, "SAMPLER", sampler), patch.object(smoke, "probe", disconnect),
                      self.assertRaisesRegex(kind, "lookup-late") as caught):
                    smoke.measure(Path(tmp), "tiny")
                self.assertIs(type(caught.exception), kind)

    def test_stalled_memory_monitor_is_fatal_before_or_after_first_sample(self):
        with tempfile.TemporaryDirectory() as tmp:
            host = Path(tmp) / "host"
            sampler = Path(tmp) / "sampler"
            host.write_text("#!/usr/bin/env python3\ninput()\nprint(1234, flush=True)\ninput()\ninput()\n")
            host.chmod(0o755)
            for sample in ("", "print('{\"pressure\":\"normal\",\"freeAndCached\":123,\"available\":456}', flush=True)"):
                sampler.write_text(f"#!/usr/bin/env python3\nimport time\n{sample}\ntime.sleep(10)\n")
                sampler.chmod(0o755)
                with (self.subTest(sample=sample), patch.object(smoke, "HOST", host),
                      patch.object(smoke, "SAMPLER", sampler), patch.object(smoke, "SAMPLE_TIMEOUT", 0.3),
                      self.assertRaisesRegex(RuntimeError, "stopped responding")):
                    smoke.measure(Path(tmp), "tiny")

    def test_watchdog_gives_each_request_its_own_budget(self):
        def slow_cases(host, directory, model_id, row, imported, test, begin, min_context, fixed_config):
            for case in test["cases"][:4]:
                begin(case["id"])
                time.sleep(0.2)
                self.assertIsNone(host.poll())
            begin("lookup-middle")
            host.wait(timeout=3)
            raise ValueError("host stopped")

        with tempfile.TemporaryDirectory() as tmp:
            host = Path(tmp) / "host"
            sampler = Path(tmp) / "sampler"
            host.write_text("#!/usr/bin/env python3\ninput()\n")
            host.chmod(0o755)
            sampler.write_text("#!/usr/bin/env python3\nimport time\nwhile True:\n"
                               " print('{\"pressure\":\"normal\",\"freeAndCached\":123,\"available\":456}', flush=True)\n time.sleep(0.05)\n")
            sampler.chmod(0o755)
            with (patch.object(smoke, "HOST", host), patch.object(smoke, "SAMPLER", sampler),
                  patch.object(smoke, "probe", slow_cases), patch.object(smoke, "WATCHDOG_SECONDS", 0.6),
                  self.assertRaisesRegex(smoke.TrialInterrupted, "watchdog during lookup-middle")):
                smoke.measure(Path(tmp), "tiny", test=smoke.context_test(64))

    def test_short_window_shuts_down_before_generation_and_remains_retryable(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            host, sampler = root / "host", root / "sampler"
            loaded = json.dumps(dict(type="loaded", modelID="tiny", modelMemory=dict(contextTokens=30720)))
            host.write_text("#!/usr/bin/env python3\nfrom pathlib import Path\nimport sys\n"
                            "input()\nprint(1234, flush=True)\ninput()\n"
                            f"print({loaded!r}, flush=True)\n"
                            "assert not sys.stdin.read()\nPath(__file__).with_name('finished').touch()\n")
            sampler.write_text("#!/usr/bin/env python3\nimport sys, time\n"
                               "print('{\"pressure\":\"normal\",\"freeAndCached\":123,\"available\":456}', flush=True)\n"
                               "if '--interval-ms' in sys.argv: time.sleep(10)\n")
            for path in (host, sampler):
                path.chmod(0o755)

            @contextmanager
            def http(port, route, key):
                self.assertEqual(route, "/api/ps")
                yield io.StringIO('{"models":[{"name":"tiny","context_length":30720}]}'), 0

            with (patch.object(smoke, "HOST", host), patch.object(smoke, "SAMPLER", sampler),
                  patch.object(compare, "http", http),
                  self.assertRaisesRegex(smoke.TrialInterrupted, "Loaded 30,720 tokens, need at least 32,768")):
                smoke.measure(root, "tiny", test=smoke.context_test(64), min_context=32768)
            self.assertTrue((root / "finished").exists())

    def test_explicit_large_windows_use_only_the_eval_host_and_keep_short_case_limits(self):
        for size, rows in ((32768, 2246), (65536, 4430), (131072, 8799), (262144, 32768)):
            test = smoke.context_test(rows)
            event = dict(type="loaded", modelID="tiny", modelMemory={"contextTokens": size})
            host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO("1\n" + json.dumps(event) + "\n"))
            requests = []

            @contextmanager
            def http(port, route, key):
                self.assertEqual(route, "/api/ps")
                yield io.StringIO(json.dumps({"models": [{"name": "tiny", "context_length": size}]})), 0

            def chat(host, port, key, model, messages, expected, timeout):
                requests.append((messages, timeout))
                return dict(status="pass", reply=expected)

            with (self.subTest(size=size), patch.object(compare, "http", http),
                  patch.object(smoke, "chat", chat), patch("sys.stderr")):
                smoke.probe(host, Path("/models"), "tiny", {}, test=test, min_context=size)
                command = json.loads(host.stdin.getvalue().splitlines()[1])
                self.assertEqual(command["operation"], "eval_load" if size > 32768 else "load")
                self.assertEqual(command.get("context"), size if size > 32768 else None)
                self.assertEqual([m for m, _ in requests], [c["messages"] for c in test["cases"]])
                retrieval = 3600 if size > 32768 else 600
                self.assertEqual([t for _, t in requests], [300] * 3 + [retrieval] * 3 + [300] * 12)
                self.assertLess(len(json.dumps(requests[3][0])), 1_048_576 - 1024)

    def test_fixed_settings_reach_the_host_and_mismatched_allocations_never_generate(self):
        config = dict(kv_cache="q8_0", microbatch_tokens=128)
        requested = dict(contextTokens=8192, microbatchTokens=128, batchTokens=512, quantized=True)
        for changes in ({}, dict(contextTokens=32768), dict(microbatchTokens=512),
                        dict(batchTokens=128), dict(quantized=False), dict(quantized=None)):
            actual = requested | changes
            event = dict(type="loaded", modelID="tiny", modelMemory=actual)
            host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO("1\n" + json.dumps(event) + "\n"))

            @contextmanager
            def http(port, route, key):
                self.assertEqual(route, "/api/ps")
                active = dict(name="tiny", context_length=actual["contextTokens"])
                yield io.StringIO(json.dumps(dict(models=[active]))), 0

            with (self.subTest(changes=changes), patch.object(compare, "http", http),
                  patch.object(smoke, "chat", return_value=dict(status="pass")) as chat):
                if changes:
                    with self.assertRaisesRegex(ValueError, "exact requested"):
                        smoke.probe(host, Path("/models"), "tiny", {}, min_context=8192, fixed_config=config)
                    chat.assert_not_called()
                else:
                    smoke.probe(host, Path("/models"), "tiny", {}, min_context=8192, fixed_config=config)
                    chat.assert_called_once()
                    command = json.loads(host.stdin.getvalue().splitlines()[1])
                    self.assertEqual(command, dict(operation="eval_load", directory="/models", model="tiny",
                                                   context=8192, fixed_config=config))

    def test_imports_use_the_temporary_api_id_and_keep_the_public_pin(self):
        opaque = "gguf-" + "1" * 24
        events = [dict(type="loaded", modelID=opaque, modelMemory={"contextTokens": 128}),
                  dict(type="complete", usage=dict(inputTokens=6, outputTokens=2, cachedInputTokens=0))]
        host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO("1\n" + "\n".join(map(json.dumps, events))))
        row = dict(modelId="stable-id")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "model.gguf"
            path.write_bytes(b"test")

            @contextmanager
            def http(port, route, key, payload=None, *, timeout=None):
                if route == "/api/ps":
                    loaded = dict(name=opaque, context_length=128, size=4)
                    yield io.StringIO(json.dumps({"models": [loaded]})), 0
                else:
                    self.assertEqual(payload["model"], opaque)
                    self.assertEqual(payload["messages"], [dict(role="user", content=smoke.TEST["prompt"])])
                    yield [chunk("42", model=opaque), stop(model=opaque)], 0

            with patch.object(compare, "http", http):
                smoke.probe(host, path.parent, row["modelId"], row, path, min_context=128)
            self.assertEqual(json.loads(host.stdin.getvalue().splitlines()[1])["model"], str(path))
            self.assertEqual(row["status"], "pass")
            self.assertEqual(row["modelId"], "stable-id")
            self.assertNotIn(opaque, json.dumps(row))
            self.assertNotIn(tmp, json.dumps(row))

    def test_case_answers_follow_the_history_and_only_retrieval_scales(self):
        checks = smoke.context_test(512)["cases"]
        self.assertEqual(checks, smoke.context_test(512)["cases"])
        self.assertEqual(len({c["id"] for c in checks}), 18)
        for check, short in zip(checks, smoke.context_test(64)["cases"], strict=True):
            turns = check["messages"]
            self.assertEqual([t["role"] for t in turns], ["user", "assistant"] * (len(turns) // 2) + ["user"])
            question = turns[-1]["content"]
            self.assertNotIn(check["expected"], question)
            if check["skill"] == "context_retrieval":
                target = question.split("parcel ")[1].split("?")[0]
                lines = turns[0]["content"].splitlines()[2:]
                self.assertEqual(len(lines), 512)
                self.assertEqual(lines[int(target) - 1], f"Parcel {target} | {check['expected']}")
            else:
                self.assertEqual(short, check)
                if check["skill"] == "conversation_recall":
                    self.assertEqual(turns[1]["content"], check["expected"])
                elif check["skill"] == "multi_step_reasoning":
                    parcel = turns[1]["content"].rstrip(".")
                    self.assertIn(f"{parcel} has code {check['expected']}.", turns[2]["content"])

    def test_independent_scores_and_messages_survive_bad_replies_and_limits(self):
        test = smoke.context_test(64)
        checks = test["cases"]
        replies = [c["expected"] for c in checks]
        replies[0], replies[1], replies[4] = "incorrect", "", None
        events = [dict(type="loaded", modelID="tiny", modelMemory={"contextTokens": 8192})]
        for reply in replies:
            events.append(dict(type="error", message="Local API generation failed.") if reply is None else
                          dict(type="complete", usage=dict(inputTokens=100, outputTokens=2, cachedInputTokens=0)))
        host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO("1\n" + "\n".join(map(json.dumps, events))))
        requests = []
        timeouts = []

        @contextmanager
        def http(port, route, key, payload=None, *, timeout=None):
            if route == "/api/ps":
                yield io.StringIO(json.dumps({"models": [{"name": "tiny", "context_length": 8192}]})), 0
            else:
                reply = replies[len(requests)]
                requests.append(copy.deepcopy(payload["messages"]))
                timeouts.append(timeout)
                if reply is None:
                    raise RuntimeError("The prompt and output require 9000 tokens. The loaded context has 8192.")
                yield [chunk(reply), stop(prompt_eval_count=100)], smoke.clock()

        row = {}
        with patch.object(compare, "http", http), patch("sys.stderr", new_callable=io.StringIO) as log:
            smoke.probe(host, Path("/models"), "tiny", row, test=test)
        self.assertIn("Check 18/18", log.getvalue())
        self.assertNotIn("Parcel 42 |", log.getvalue())
        self.assertEqual(requests, [c["messages"] for c in checks])
        self.assertEqual(timeouts, [smoke.WATCHDOG_SECONDS] * 3 + [smoke.RETRIEVAL_SECONDS] * 3
                         + [smoke.WATCHDOG_SECONDS] * 12)
        self.assertEqual(row["status"], "partial")
        self.assertEqual(row["scores"], {
            "conversation_recall": dict(correct=1, scored=3, total=3, accuracy=1/3),
            "context_retrieval": dict(correct=2, scored=2, total=3, accuracy=1),
            **{skill: dict(correct=3, scored=3, total=3, accuracy=1)
               for skill in ("multi_step_reasoning", "information_extraction", "scheduling", "debugging")}})
        self.assertEqual(row["cases"][4]["requiredTokens"], 9000)
        self.assertIn("2/2 (1 unscored)", context_checks.describe(row["scores"]))
        self.assertIn("Unscored · need 9,000 tokens", log.getvalue())

    def test_long_directory_mismatch_reports_only_the_exact_code_in_the_prompt(self):
        check = smoke.context_test(2235)["cases"][3]
        self.assertIn("parcel 223?", check["messages"][-1]["content"])
        self.assertEqual(check["expected"], "865154")
        reply = dict(status="mismatch", reply="438780")
        self.assertEqual(context_checks.matched_parcel(check, reply), "Parcel 2233")
        self.assertIsNone(context_checks.matched_parcel(check, dict(reply, reply="438780.")))
        self.assertIsNone(context_checks.matched_parcel(check, dict(reply, status="truncated")))
        self.assertIsNone(context_checks.matched_parcel(smoke.context_test(64)["cases"][3], reply))

    def test_no_score_when_a_check_cannot_run(self):
        rows = [dict(skill="context_retrieval", status=s)
                for s in ("context_limit", "generation_error", "context_limit")]
        summary = context_checks.scores(rows)
        self.assertIsNone(summary["context_retrieval"]["accuracy"])
        self.assertIn("context retrieval n/a (3 unscored)", context_checks.describe(summary))

    def test_native_context_limit_is_distinct_from_a_wrong_answer(self):
        error = dict(type="error", message="Local API generation failed.")
        host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO(json.dumps(error)))
        overflow = "The prompt and output require 9000 tokens. The loaded context has 8192."
        with patch.object(compare, "http", side_effect=RuntimeError(json.dumps({"error": overflow}))):
            result = smoke.chat(host, 1, "key", "tiny", [{}, {}, {}], "123456")
        self.assertEqual(result, dict(status="context_limit", requiredTokens=9000))

    def test_import_manifest_rejects_unsafe_paths_and_never_overrides_bundled_pins(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.sqlite"
            db = sqlite3.connect(path)
            self.addCleanup(db.close)
            db.executescript("""
                CREATE TABLE catalog(schema_version, catalog_version);
                INSERT INTO catalog VALUES(2, 3);
                CREATE TABLE catalog_scores(model_id,points);
                INSERT INTO catalog_scores VALUES('new',23);
                CREATE TABLE chat_downloads(id,display_name,repository,quantization,archived,
                    entry_file, entry_sha256, size_bytes, file_count, source, disk_backed_weight_bytes,
                    status, context_tokens);
                INSERT INTO chat_downloads VALUES('new','New','a/b','Q8_0',0,'a.gguf','a',100,1,'ollama',NULL,NULL,32768),
                    ('old','Old','a/b','Q8_0',0,'b.gguf','b',1,1,'hugging_face',NULL,NULL,4096),
                    ('split','Split','a/b','Q8_0',0,'c.gguf','c',2,2,'hugging_face',NULL,NULL,8192);
            """)
            models, run = {"old": {"file": "original.gguf"}}, {}
            smoke.add_imports(models, run, path)
            self.assertEqual(set(models), {"old", "new"})
            self.assertEqual(models["old"], {"file": "original.gguf"})
            self.assertEqual(smoke.identity(models["new"])["load_method"], "file")
            self.assertEqual(models["new"]["points"], 23)
            self.assertEqual(models["new"]["context"], 32768)
            self.assertEqual(run, dict(import_catalog_version=3, import_catalog_sha256=compare.digest(path)))
            [excluded] = smoke.oversized_imports(models, path.parent, 90, set())
            self.assertEqual(excluded["model_id"], "new")
            self.assertEqual(smoke.oversized_imports(models, path.parent, 100, set()), [])
            self.assertEqual(smoke.oversized_imports(models, path.parent, 90, {"new"}), [])
            models["new"]["disk_backed_weight_bytes"] = 20
            self.assertEqual(smoke.oversized_imports(models, path.parent, 90, set()), [])
            db.execute("UPDATE chat_downloads SET entry_file='../secret.gguf'")
            db.commit()
            with self.assertRaisesRegex(ValueError, "Unsafe"):
                smoke.add_imports({}, {}, path)

    def test_exact_visible_answer_and_clean_stop(self):
        with patch.object(smoke, "clock", side_effect=[11, 14, 19, 24]):
            result = smoke.answer([chunk("  "), chunk("4"), chunk("2\n"), stop()], "tiny", 7)
        self.assertEqual(result, dict(status="pass", reply="42", inputTokens=6, outputTokens=2, ttftNs=7, replyNs=17))

    def test_duplicate_fields_cannot_turn_a_wrong_answer_or_critical_sample_into_a_success(self):
        line = '{"model":"tiny","done":false,"message":{"role":"assistant","content":"41","content":"42"}}'
        with self.assertRaisesRegex(ValueError, "Duplicate JSON field"):
            smoke.answer([line, stop()], "tiny", 0)
        sample = '{"pressure":"critical","pressure":"normal","available":400,"freeAndCached":100}'
        with self.assertRaisesRegex(ValueError, "Duplicate JSON field"):
            smoke.memory_sample(sample)
        with (patch.object(compare, "output", return_value=sample),
              self.assertRaisesRegex(ValueError, "Duplicate JSON field")):
            smoke.wait_for_memory()

    def test_extra_text_is_explained_without_changing_the_exact_score(self):
        for reply, note in [("840957.", True), ("I gave 840957.", True), ("8409570", False),
                            ("915063 or 840957", False), ("840957", False)]:
            @contextmanager
            def http(*args, **kwargs):
                yield [chunk(reply), stop()], smoke.clock()

            event = dict(type="complete", usage=dict(inputTokens=6, outputTokens=2, cachedInputTokens=0))
            host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO(json.dumps(event)))
            with (self.subTest(reply=reply), patch.object(compare, "http", http),
                  patch("sys.stderr", new_callable=io.StringIO) as log):
                outcome = smoke.chat(host, 1, "key", "tiny", [], "840957")
                self.assertEqual(outcome["status"], "pass" if reply == "840957" else "mismatch")
                self.assertEqual("exact match required" in log.getvalue(), note)

    def test_reused_prompt_cannot_be_counted_as_fresh_input(self):
        @contextmanager
        def http(*args, **kwargs):
            yield [chunk("42"), stop()], smoke.clock()

        event = dict(type="complete", usage=dict(inputTokens=6, outputTokens=2, cachedInputTokens=5))
        host = SimpleNamespace(stdin=io.StringIO(), stdout=io.StringIO(json.dumps(event)))
        with patch.object(compare, "http", http), self.assertRaisesRegex(ValueError, "cached input"):
            smoke.chat(host, 1, "key", "tiny", [], "42")

    def test_formatting_wrong_arithmetic_empty_and_length_are_not_passes(self):
        for reply, reason, expected in [("42.", "stop", "mismatch"), ("52", "stop", "mismatch"),
                                        ("\n", "stop", "empty"), ("42", "length", "truncated"),
                                        ("", "length", "truncated")]:
            with self.subTest(reply=reply, reason=reason):
                result = smoke.answer([chunk(reply), stop(reason)], "tiny", 0)
                self.assertEqual(result["status"], expected)
                self.assertEqual(result["ttftNs"] is None, not reply.strip())

    def test_transport_and_identity_errors_cannot_be_reported_as_answers(self):
        for lines in [[chunk("42")], [chunk("42"), stop(), stop()], [chunk("42"), stop("cancelled")],
                      ["null"], ["[]"], [chunk(message=None)], [chunk(message={"role": "assistant", "content": 42})],
                      [chunk(message={})], [chunk(error={})], [chunk(done=True)],
                      [chunk("42", model="other"), stop()], [chunk("42"), stop(eval_count=129)],
                      [chunk("42"), stop(eval_count=0)], [chunk("42"), stop(done="true")],
                      [chunk("42"), stop(eval_count=True)], [chunk("42"), stop(prompt_eval_count=2.5)],
                      [chunk("42"), chunk(error="failed")],
                      [chunk(message=dict(role="assistant", content="42", thinking="hidden")), stop()]]:
            with self.subTest(lines=lines), self.assertRaises(ValueError):
                smoke.answer(lines, "tiny", 0)

    def test_all_shards_are_required_but_contents_are_not_verified(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            files = []
            for name in ("entry.gguf", "lookup.gguf"):
                path = directory / name
                path.write_bytes(name.encode())
                files.append(dict(file=name, size=path.stat().st_size, sha256=compare.digest(path)))
            pin = files[0] | dict(id="split", shards=files, size=sum(f["size"] for f in files))
            self.assertEqual([p["filename"] for p in weights.artifacts(pin)], ["entry.gguf", "lookup.gguf"])
            (directory / "lookup.gguf").write_bytes(b"changed")
            with weights.prepared(directory, pin) as folder:
                self.assertEqual(folder, directory)
            (directory / "lookup.gguf").unlink()
            with self.assertRaisesRegex(weights.WeightError, "Missing files"), weights.prepared(directory, pin):
                self.fail("Missing shard reached inference")

    def test_validate_existing_trials_recomputes_answers_counts_and_scores(self):
        test = smoke.context_test(64)
        cases = [dict(id=c["id"], skill=c["skill"], status="pass", answer=c["expected"],
                      input_tokens=100, output_tokens=6, reply_ns=100, ttft_ns=70) for c in test["cases"]]
        record = dict(status="complete", cases=cases, scores=context_checks.scores(cases), **measurements())
        smoke.validate_trial(test, record)
        record.update(start_swap_bytes=100, end_swap_bytes=150, peak_swap_bytes=200,
                      swap_in_bytes=1000, swap_out_bytes=1500)
        smoke.validate_trial(test, record)
        for change in [
            lambda r: r.update(peak_swap_bytes=125),
            lambda r: r.pop("swap_out_bytes"),
            lambda r: r.update(status="partial"),
            lambda r: r.update(memory_samples=1),
            lambda r: r.update(min_free_cached_bytes=501),
            lambda r: r.update(weight_bytes=False),
            lambda r: r.pop("tested_at"),
            lambda r: r["cases"].pop(),
            lambda r: r["cases"].__setitem__(0, r["cases"][1]),
            lambda r: r["cases"][2].update(skill="context_retrieval"),
            lambda r: r["cases"][3].update(answer="wrong"),
            lambda r: r["cases"][4].update(status="empty"),
            lambda r: r["cases"][5].update(input_tokens=True),
            lambda r: r["cases"][6].update(output_tokens=129),
            lambda r: r["cases"][7].update(ttft_ns=101),
            lambda r: r["cases"][8].update(input_tokens=4097),
            lambda r: r["cases"][-1].update(answer="attempts <= 3"),
            lambda r: r["scores"]["context_retrieval"].update(correct=1234),
            lambda r: r["scores"]["conversation_recall"].update(accuracy=True),
            lambda r: r["scores"]["conversation_recall"].update(scored=1),
        ]:
            corrupted = copy.deepcopy(record)
            change(corrupted)
            with self.subTest(change=change), self.assertRaises(ValueError):
                smoke.validate_trial(test, corrupted)
        cases[0] = dict(id="recall-1", skill="conversation_recall", status="generation_error")
        cases[3] = dict(id="lookup-early", skill="context_retrieval", status="context_limit", required_tokens=5000)
        cases[6].update(status="truncated")
        record.update(status="partial", scores=context_checks.scores(cases))
        smoke.validate_trial(test, record)
        cases[3]["required_tokens"] = 1024
        with self.assertRaisesRegex(ValueError, "context limit"):
            smoke.validate_trial(test, record)

    def test_a_declined_load_has_no_generation_measurements(self):
        pin = dict(id="tiny", display_name="Tiny", repository="example/tiny", quantization="Q8_0",
                   file="tiny.gguf", size=1, sha256="a" * 64)
        row = dict(modelId="tiny", date="2026-12-30T10:00:00Z", loadNs=123, status="memory",
                   failure=dict(reason="metal", fit=dict(metalBytes=200, metalLimitBytes=150, contextTokens=4096,
                                                        systemBytes=220, systemLimitBytes=250)),
                   memory=dict(samples=4, startAvailable=100, minAvailable=50, startFreeAndCached=70,
                               minFreeAndCached=40, peakPressure="normal"))
        result = smoke.result(pin, row)
        smoke.validate_trial(smoke.TEST, result)
        for key in ("resource", "load_ns", "attempted_context_tokens", "min_available_bytes"):
            truncated = result.copy()
            del truncated[key]
            with self.subTest(key=key), self.assertRaises(ValueError):
                smoke.validate_trial(smoke.TEST, truncated)
        self.assertEqual((result["resource"], result["required_metal_bytes"], result["metal_limit_bytes"]),
                         ("metal", 200, 150))
        self.assertEqual((result["required_system_bytes"], result["system_limit_bytes"]), (220, 250))
        self.assertEqual(result["attempted_context_tokens"], 4096)
        for missing in ("answer", "ttft_ns", "context_tokens", "reply_ns", "kv_cache", "output_tokens"):
            self.assertNotIn(missing, result)
        with self.assertRaises(ValueError):
            smoke.result(pin, row | dict(modelId="other"))

    def test_resume_preserves_completed_trials_and_checks_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            report = Path(tmp) / "report.json"
            pin = dict(id="tiny", display_name="Tiny", repository="example/tiny", quantization="Q8_0",
                       file="tiny.gguf", size=1, sha256="a" * 64)
            trial = smoke.identity(pin) | dict(status="pass", answer="42", input_tokens=10, output_tokens=2,
                                                reply_ns=200, ttft_ns=50, **measurements())
            prior = dict(test=smoke.TEST, machine=dict(id="mac-01", chip="Test", memory_bytes=2**30),
                         run=dict(id="test", hancho_revision="a" * 40), results=[trial])
            smoke.save(report, prior)
            args = ["smoke", "--version=1", tmp, "--smoke", "--machine-id", "mac-01", "--run-id", "test", "--model", "tiny",
                    "--output", str(report)]
            catalog = dict(version=10, models=[pin])
            header = copy.deepcopy(prior) | dict(results=[])
            with (patch("sys.argv", args), patch.object(compare, "output", return_value=json.dumps(catalog)),
                  patch.object(smoke, "report", return_value=header), patch.object(smoke, "measure") as measure,
                  patch("sys.stdout")):
                smoke.main()
                measure.assert_not_called()
                with (patch("sys.argv", [*args, "--min-context", "32768"]),
                      self.assertRaises(SystemExit), patch("sys.stderr")):
                    smoke.main()
                self.assertEqual(json.loads(report.read_text()), prior)
                measure.assert_not_called()
                header["machine"]["id"] = "different-mac"
                with self.assertRaises(SystemExit), patch("sys.stderr"):
                    smoke.main()
                self.assertEqual(json.loads(report.read_text()), prior)
                header["machine"]["id"] = "mac-01"
                prior["results"][0]["files"][0]["sha256"] = "b" * 64
                smoke.save(report, prior)
                with self.assertRaises(SystemExit), patch("sys.stderr"):
                    smoke.main()
