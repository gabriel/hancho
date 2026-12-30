"""Black-box tests for the packaged Rust CLI. No app, Keychain or model downloads."""

from contextlib import contextmanager
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import threading
import unittest


CLI = Path(sys.argv.pop(1)).resolve()


class CommandTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        cls.env = {k: v for k, v in os.environ.items() if not k.startswith("HANCHO_")}
        cls.env.update(HANCHO_MODELS_DIR=str(root / "Models"), HANCHO_DATA_DIR=str(root / "Data"))
        cls.cli = root / "bin/hancho"
        cls.cli.parent.mkdir()
        cls.cli.symlink_to(CLI)
        cls.model = root / "tiny chat.gguf"
        fixture = root / "fixture.swift"
        fixture.write_text(Path("Tests/HanchoTests/TinyModel.swift").read_text() +
                           "\ntry TinyModel.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), contextLength: 4096)\n")
        subprocess.run(["xcrun", "swift", fixture, cls.model], check=True, timeout=60)

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.env = dict(self.env, HANCHO_MODELS_DIR=str(self.root / "Models"), HANCHO_DATA_DIR=str(self.root / "Data"))

    def command(self, *args, stdin="", success=True, **env):
        result = subprocess.run([self.cli, *args], env={**self.env, **env}, input=stdin, text=True,
                                capture_output=True, timeout=45)
        self.assertEqual(result.returncode == 0, success, f"{args}: {result.stdout}\n{result.stderr}")
        return result

    def output(self, *args, **kwargs):
        return json.loads(self.command(*args, "--json", **kwargs).stdout)

    def test_offline_discovery_and_help(self):
        self.assertIn("hancho", self.command("--version").stdout)
        self.assertIn("hancho run", self.command("--help").stdout)
        for shell in ("bash", "zsh", "fish"):
            self.assertIn("hancho", self.command("completions", shell).stdout)
        self.assertEqual(self.output("list"), [])
        rows = self.output("search", "Qwen", "--quant", "Q4_K_M", "--max-ram", "16", "--limit", "2")
        self.assertEqual(len(rows), 2)
        self.assertLessEqual(rows[0]["size"], rows[1]["size"])
        self.assertTrue(all(r["estimated_ram"] <= 16 * 2**30 and not r["installed"] for r in rows))
        detail = self.output("show", rows[0]["id"])
        table = self.command("search", rows[0]["id"]).stdout
        self.assertIn(rows[0]["name"], table)
        self.assertIn(rows[0]["quantization"], table)
        self.assertEqual(detail["quantization"], "Q4_K_M")
        self.assertIn("sha256", detail)
        self.command("run", detail["id"], "Hi", success=False)
        self.command("pull", "unknown", success=False)
        self.assertFalse(Path(self.env["HANCHO_MODELS_DIR"]).exists())
        self.assertFalse(Path(self.env["HANCHO_DATA_DIR"]).exists())
        self.assertEqual(self.output("show", self.model)["context"], 4096)
        self.assertIn("freeAndCached", self.output("memory"))
        self.assertIsInstance(self.output("search", "--fits"), list)
        self.assertIsInstance(self.output("search", "--runnable"), list)
        self.assertIsInstance(self.output("search", "--recommended"), list)
        self.command("search", "--max-ram", "16", "--fits", success=False)

    def test_file_management_is_scoped_and_noninteractive_removal_requires_confirmation(self):
        folder = Path(self.env["HANCHO_MODELS_DIR"])
        folder.mkdir()
        data = self.model.read_bytes()
        name = "hf-" + hashlib.sha256(data).hexdigest()
        file = folder / (name + ".gguf")
        file.write_bytes(data)
        self.assertEqual(self.command("list", "-q").stdout.strip(), name)
        self.assertTrue(self.output("verify", name)["verified"])
        file.write_bytes(b"incorrect")
        self.command("verify", name, success=False)
        file.write_bytes(data)
        self.command("rm", name, stdin="yes\n", success=False)
        self.command("rm", file, "--yes", success=False)
        self.assertTrue(file.exists())
        self.assertTrue(self.output("rm", name, "--yes")["removed"])
        self.assertFalse(file.exists())

    def test_prompt_pipeline_and_private_resume(self):
        transcript = self.root / "chat.json"
        first = self.command("run", self.model, "Summarize", "--session", transcript, "--stats", stdin="a\nb\n")
        self.assertEqual(first.stdout, "OK\n")
        self.assertIn("output tokens", first.stderr)
        self.assertEqual(json.loads(transcript.read_text())["messages"][0]["content"], "Summarize\n\na\nb\n")
        self.assertEqual(transcript.stat().st_mode & 0o077, 0)
        second = self.output("run", self.model, "Follow up", "--session", transcript, "--no-stream")
        self.assertEqual(second["text"], "Again")
        self.assertGreater(second["usage"]["inputTokens"], 0)
        self.assertFalse(second["truncated"])
        before = transcript.read_bytes()
        self.command("run", self.model, "Overflow", "--max-tokens", "8192", "--session", transcript, success=False)
        self.assertEqual(before, transcript.read_bytes())
        file = self.root / "question"
        file.write_text("Hello")
        self.assertEqual(self.command("run", self.model, "-f", file, "--system", "Be brief.",
                                      "--no-stream", "--max-tokens", "8").stdout, "Again\n")
        self.command("run", self.model, "--max-tokens", "0", success=False)
        self.command("run", self.model, stdin="  ", success=False)

    def test_dialogue_uses_the_warm_model_and_clear_resets_history(self):
        process = self.command("run", self.model, "-i", "--json",
                               stdin="Hello\nFollow up\n/undo\nRetry\n/clear\nHi\n/exit\nIgnored\n")
        rows = [json.loads(line) for line in process.stdout.splitlines()]
        self.assertEqual([r["text"] for r in rows], ["OK", "Again", "Again", "OK"])
        self.assertGreater(rows[1]["usage"]["cachedInputTokens"], 0)

    def test_bench_times_complete_uncached_prompts(self):
        another = self.root / "second.gguf"
        another.write_bytes(self.model.read_bytes())
        rows = self.output("bench", self.model, another, "--runs", "2", "--prompt", "Test")
        self.assertEqual([row["model"] for row in rows], [str(self.model), str(another)])
        for row in rows:
            self.assertEqual(row["memory"]["contextTokens"], 4096)
            self.assertGreater(row["load_seconds"], 0)
            self.assertGreater(row["median_tokens_per_second"], 0)
            self.assertGreater(row["median_first_text_seconds"], 0)
            self.assertEqual(len(row["trials"]), 2)
            for trial in row["trials"]:
                self.assertEqual(trial["usage"]["cachedInputTokens"], 0)
                self.assertEqual(trial["usage"]["outputTokens"], 1)
                self.assertNotIn("text", trial)
        self.command("bench", self.model, "--runs", "0", success=False)
        self.command("bench", self.model, self.model, success=False)

    def test_interrupted_api_reply_is_never_saved_or_reported_as_complete(self):
        calls = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                calls.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"models":[{"model":"test"}]}')

            def do_POST(self):
                calls.append(self.path)
                self.rfile.read(int(self.headers["Content-Length"]))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"model":"test","message":{"content":"partial"},"done":false}\n')

        transcript = self.root / "api.json"
        with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
            port = server.server_port
            thread = threading.Thread(target=server.serve_forever, args=(0.05,))
            thread.start()
            try:
                env = {"HANCHO_API_KEY": self.command("keygen").stdout.strip(), "HANCHO_PORT": str(port)}
                result = self.command("chat", "hello", "--session", transcript, "--json", success=False, **env)
                self.assertEqual(result.stdout, "")
                self.assertIn("closed", json.loads(result.stderr)["error"])
                self.assertFalse(transcript.exists())
                self.assertEqual(calls, ["/api/ps", "/api/chat"])
            finally:
                server.shutdown()
                thread.join()
        with socket.socket() as probe:
            self.assertNotEqual(probe.connect_ex(("127.0.0.1", port)), 0)

    @contextmanager
    def server(self, key):
        log = self.root / "server.log"
        with log.open("w") as errors, subprocess.Popen(
            [self.cli, "serve", self.model, "--port", "0", "--json"], text=True, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=errors, env=dict(self.env, HANCHO_API_KEY=key),
        ) as process:
            try:
                self.assertTrue(select.select([process.stdout], [], [], 45)[0], log.read_text())
                line = process.stdout.readline()
                self.assertTrue(line, log.read_text())
                self.assertNotIn(key, line)
                self.assertNotIn(str(self.model), line)
                info = json.loads(line)
                yield info
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                        self.fail("The foreground server did not stop on SIGTERM")
        self.assertEqual(process.returncode, 0, log.read_text())
        self.assertNotIn(key, log.read_text())
        with socket.socket() as probe:
            self.assertNotEqual(probe.connect_ex(("127.0.0.1", info["port"])), 0)

    def test_authenticated_server_and_client(self):
        key = self.command("keygen").stdout.strip()
        other = self.output("keygen")["key"]
        self.assertNotEqual(key, other)
        self.command("serve", self.model, "--port", "0", success=False)
        with self.server(key) as server:
            port = server["port"]
            self.assertGreater(port, 0)
            self.assertEqual(server["url"], f"http://127.0.0.1:{port}")
            self.assertTrue(server["model"].startswith("gguf-"))
            wrong = self.command("status", "--port", str(port), HANCHO_API_KEY=other, success=False)
            self.assertNotIn(other, wrong.stderr)
            self.assertIn("rejected", wrong.stderr)
            key_file = self.root / "key"
            key_file.write_text(key + "\n")
            env = {"HANCHO_API_KEY_FILE": str(key_file), "HANCHO_PORT": str(port),
                   "HTTP_PROXY": "http://127.0.0.1:1", "NO_PROXY": ""}
            status = self.output("status", **env)
            self.assertEqual(status["model"]["model"], server["model"])
            self.assertEqual(status["model"]["context_length"], 4096)
            self.command("chat", "--model", "wrong", "Test", success=False, **env)
            streamed = self.command("chat", "-i", stdin="Hello\nFollow up\n", **env)
            self.assertEqual(streamed.stdout, "OK\nAgain\n")
            reply = self.output("chat", "--effort", "none", "--max-tokens", "8", stdin="Hi", **env)
            self.assertEqual(reply["text"], "OK")
            self.assertEqual(reply["usage"]["outputTokens"], 1)
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            try:
                payload = {"model": server["model"], "messages": [{"role": "user", "content": "Hi"}]}
                conn.request("POST", "/v1/chat/completions", json.dumps(payload),
                             {"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
                data = json.loads(conn.getresponse().read())
                self.assertEqual(data["choices"][0]["message"]["content"], "OK")
            finally:
                conn.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
