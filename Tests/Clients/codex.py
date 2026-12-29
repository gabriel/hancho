"""Opt-in integration test for Hancho's real loopback server and Codex CLI."""

import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile


PROMPT = (
    "Use exec_command with only the cmd argument. Run `cat challenge.txt`, then "
    "`cat` the filename it returns. The second file contains a verification code. "
    "Reply with the exact code alone on one line, with no other text or formatting."
)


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


def main():
    cli = shutil.which(os.environ.get("HANCHO_CODEX", "codex"))
    if not cli:
        raise SystemExit("Install Codex CLI or set HANCHO_CODEX to its executable")
    port = int(os.environ["HANCHO_TEST_PORT"])
    key = os.environ["HANCHO_TEST_OPENAI"]
    profile = Path("docs/hancho.config.toml").read_text()

    # No user profile, cloud credentials, MCP servers or repository instructions.
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="hancho-cli-") as temp:
        root = Path(temp)
        home, work, tmp = root / "home", root / "workspace", root / "tmp"
        config = home / "codex"
        for path in (config, work, tmp):
            path.mkdir(parents=True)
        (config / "hancho.config.toml").write_text(
            profile.replace("127.0.0.1:11437", f"127.0.0.1:{port}")
        )
        # Neither the random filename nor the answer is present in the prompt.
        filename = f"item-{secrets.token_hex(4)}.txt"
        code = f"HANCHO-{secrets.token_hex(6)}"
        (work / "challenge.txt").write_text(filename + "\n")
        (work / filename).write_text(code + "\n")
        result = subprocess.run(
            [cli, "exec", "--profile", "hancho", "--cd", str(work),
             "--disable", "goals", "--strict-config",
             "--no-subagents", "--no-read-memories", "--skip-git-repo-check",
             "--sandbox", "read-only", "--ephemeral", "--json", PROMPT],
            cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90,
            env={
                "HOME": str(home), "CODEX_HOME": str(config), "TMPDIR": str(tmp),
                "PATH": os.environ["PATH"], "PWD": str(work), "LANG": "en_US.UTF-8",
                "NO_PROXY": "127.0.0.1", "TERM": "dumb", "HANCHO_API_KEY": key,
            },
        )
        assert result.returncode == 0, f"Codex exited with status {result.returncode}"
        check_turn(result.stdout, filename, code)
        print("Codex discovered the model, read two files and returned the exact code.")


if __name__ == "__main__":
    main()
