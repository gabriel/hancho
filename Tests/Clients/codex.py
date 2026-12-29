"""Opt-in integration test for Hancho's real loopback server and both Codex clients."""

import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import signal
import sys


PROMPT = (
    "Use exec_command with only the cmd argument. Run `cat challenge.txt`, then "
    "`cat` the filename it returns. The second file contains a verification code. "
    "Reply with the exact code alone on one line, with no other text or formatting."
)


def challenge(work):
    # Neither the random filename nor the answer is present in the prompt.
    filename = f"item-{secrets.token_hex(4)}.txt"
    code = f"HANCHO-{secrets.token_hex(6)}"
    (work / "challenge.txt").write_text(filename + "\n")
    (work / filename).write_text(code + "\n")
    return filename, code


def check_turn(events, filename, code):
    outputs = []
    expected_files = ["challenge.txt", filename]
    answer = None
    completed = False
    for line in events.splitlines():
        event = json.loads(line)
        item = event.get("item", {})
        if event["type"] in ("error", "turn.failed") or item.get("type") == "error":
            raise AssertionError("Codex reported an error during the local turn")
        if event["type"] == "turn.completed":
            completed = True
        if event["type"] != "item.completed":
            continue
        if item["type"] == "command_execution":
            assert item["exit_code"] == 0, "Shell command failed"
            assert len(outputs) < 2, "Unexpected additional command"
            assert expected_files[len(outputs)] in item["command"], "Wrong file requested"
            outputs.append(item["aggregated_output"].strip())
            answer = None
        elif item["type"] == "agent_message":
            answer = item["text"].strip()
    assert completed, "Codex did not complete the turn"
    assert outputs == [filename, code], "Expected two successful, dependent shell reads"
    assert answer == code, "Final answer did not exactly match the second file"


def desktop_turn(executable, env, work, filename, code):
    """Use the same provider list, picker and thread protocol as the desktop app."""
    server = subprocess.Popen(
        [executable, "app-server", "--stdio"], cwd=work, env=env,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )

    def send(method, params, number=None):
        request = {"jsonrpc": "2.0", "method": method, "params": params}
        if number is not None:
            request["id"] = number
        server.stdin.write(json.dumps(request) + "\n")
        server.stdin.flush()
        if number is not None:
            for line in server.stdout:
                reply = json.loads(line)
                if reply.get("id") == number:
                    assert "result" in reply, f"Desktop request failed: {method}"
                    return reply["result"]
            raise AssertionError(f"Desktop disconnected during {method}")

    def timeout(*_):
        raise TimeoutError("Desktop turn timed out")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(60)
    try:
        send("initialize", {
            "clientInfo": {"name": "hancho_test", "title": "Hancho test", "version": "1"},
            "capabilities": {"experimentalApi": True},
        }, 1)
        send("initialized", {})
        providers = send("modelProvider/list", {}, 2)
        assert providers["defaultProviderId"] != "hancho", "Setup changed the default"
        assert any(p["id"] == "hancho" for p in providers["data"]), "Missing desktop provider"
        # Exercise Codex's own provider switch and its unscoped model picker.
        send("modelProvider/default/set", {"providerId": "hancho"}, 3)
        assert send("modelProvider/list", {}, 4)["defaultProviderId"] == "hancho"
        models = send("model/list", {}, 5)["data"]
        assert len(models) == 1 and models[0]["isDefault"]
        assert models[0]["displayName"] == "qwen3.5-2b-q4_k_m"
        model = models[0]["model"]
        thread = send("thread/start", {
            "model": model, "ephemeral": True,
            "sandbox": "read-only", "approvalPolicy": "never", "cwd": str(work),
        }, 6)
        assert thread["modelProvider"] == "hancho" and thread["model"] == model
        send("turn/start", {
            "threadId": thread["thread"]["id"],
            "input": [{"type": "text", "text": PROMPT}],
        }, 7)
        answer = None
        outputs = []
        for line in server.stdout:
            event = json.loads(line)
            params = event.get("params", {})
            if event.get("method") == "item/completed":
                item = params["item"]
                if item["type"] == "commandExecution":
                    assert item["exitCode"] == 0, "Desktop command failed"
                    assert len(outputs) < 2, "Unexpected desktop tool call"
                    assert ("challenge.txt", filename)[len(outputs)] in item["command"]
                    outputs.append(item["aggregatedOutput"].strip())
                    answer = None
                elif item["type"] == "agentMessage":
                    answer = item["text"].strip()
            if event.get("method") == "turn/completed":
                turn = params["turn"]
                assert turn["status"] == "completed", "Desktop turn failed"
                assert outputs == [filename, code], "Missing desktop tool results"
                assert answer == code, "Unexpected desktop answer"
                print("Desktop app-server switched to Hancho, read two files and returned the exact code.", flush=True)
                return
        raise AssertionError("Missing desktop turn completion")
    finally:
        signal.alarm(0)
        try:
            server.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            server.terminate()
            try:
                server.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.communicate()


def main():
    cli = shutil.which(os.environ.get("HANCHO_CODEX", "codex"))
    desktop = shutil.which(os.environ.get("HANCHO_CODEX_DESKTOP", cli or "codex"))
    if not cli or not desktop:
        raise SystemExit("Install Codex or set HANCHO_CODEX and HANCHO_CODEX_DESKTOP")

    # The Rust test has already run the actual installer in this temporary
    # home. No user credentials, environment token or repository instructions.
    root = Path(sys.argv[1])
    home, work, tmp = root / "home", root / "workspace", root / "tmp"
    for path in (work, tmp):
        path.mkdir()
    env = {
        "HOME": str(home), "CODEX_HOME": str(home / ".codex"), "TMPDIR": str(tmp),
        "PATH": os.environ["PATH"], "PWD": str(work), "LANG": "en_US.UTF-8", "TERM": "dumb",
    }
    # First check CLI routing with an unrelated provider and model as defaults.
    filename, code = challenge(work)
    result = subprocess.run(
        [cli, "exec", "--profile", "hancho", "--cd", str(work),
         "--disable", "goals", "--strict-config",
         "--no-subagents", "--no-read-memories", "--skip-git-repo-check",
         "--sandbox", "read-only", "--ephemeral", "--json", PROMPT],
        cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90, env=env,
    )
    assert result.returncode == 0, f"Codex exited with status {result.returncode}"
    check_turn(result.stdout, filename, code)
    print("Codex CLI read two files and returned the exact code.", flush=True)
    # Use a fresh challenge to rule out a previously cached answer.
    desktop_turn(desktop, env, work, *challenge(work))


if __name__ == "__main__":
    main()
