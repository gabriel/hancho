"""Join or start Hancho CI for the pushed checkout without opening any local windows."""

import json
import os
import subprocess
from urllib.parse import quote

REPO = "gabriel/hancho"
WORKFLOW = "actions/workflows/ci.yml"
LABELS = {"runner-ci", "hancho-isolated-account"}


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def api(path, *args):
    return json.loads(output("gh", "api", f"repos/{REPO}/{path}", *args))


def find_or_dispatch(branch, head):
    runs = api(f"{WORKFLOW}/runs", "-X", "GET", "-f", f"branch={branch}", "-f", f"head_sha={head}")
    for run in runs["workflow_runs"]:
        if (run["status"] != "completed" and run["event"] in {"pull_request", "push", "workflow_dispatch"}
                and (run["head_repository"] or {}).get("full_name") == REPO
                and run["head_branch"] == branch and run["head_sha"] == head):
            return run

    dispatch = api(f"{WORKFLOW}/dispatches", "-H", "X-GitHub-Api-Version: 2026-03-10", "-f", f"ref={branch}")
    return api(f"actions/runs/{dispatch['workflow_run_id']}")


def main():
    if os.environ.get("GITHUB_ACTIONS") == "true":
        raise SystemExit("The remote test command cannot dispatch CI recursively.")
    if output("git", "status", "--porcelain", "--untracked-files=normal"):
        raise SystemExit("Commit and push your changes first. The Mac mini only tests pushed commits.")

    head = output("git", "rev-parse", "HEAD")
    branch = output("git", "branch", "--show-current") or "main"
    refs = api(f"git/matching-refs/heads/{quote(branch)}")
    if not any(ref["ref"] == f"refs/heads/{branch}" and ref["object"]["sha"] == head for ref in refs):
        raise SystemExit(f"Push HEAD first. {REPO}:{branch} does not point to {head}.")

    run = find_or_dispatch(branch, head)
    print(f"Hancho on the Mac mini for {branch} ({head[:12]}) at {run['html_url']}", flush=True)
    if run["head_sha"] != head or run["head_branch"] != branch:
        raise SystemExit("The branch moved before CI started. Check the pushed commit and try again.")

    run_id = str(run["id"])
    subprocess.run(["gh", "run", "watch", run_id, "--repo", REPO, "--compact", "--interval", "15",
                    "--exit-status"], check=True)
    # A green workflow can still mean a hosted build or a skipped GUI test.
    jobs = api(f"actions/runs/{run_id}/jobs")["jobs"]
    if not any(job["conclusion"] == "success" and LABELS.issubset(job["labels"])
               and any(step["name"] == "Launch Hancho and run hosted tests" and step["conclusion"] == "success"
                       for step in job["steps"]) for job in jobs):
        raise SystemExit("CI did not complete the Hancho launch and hosted tests under runner-ci.")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.returncode)
