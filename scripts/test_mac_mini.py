"""Check remote test selection and completion without contacting GitHub."""

import unittest
from unittest.mock import patch

import mac_mini


class MacMiniTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict("os.environ", {"GITHUB_ACTIONS": "false"})
        env.start()
        self.addCleanup(env.stop)
        self.output = self.mock("output")
        self.output.side_effect = ["", "abc", "fix/chat"]
        self.api = self.mock("api")
        self.watch = self.mock("subprocess.run")
        self.refs = [{"ref": "refs/heads/fix/chat", "object": {"sha": "abc"}}]
        self.run_info = {"id": 42, "status": "in_progress", "event": "pull_request", "head_branch": "fix/chat",
                         "head_sha": "abc", "head_repository": {"full_name": mac_mini.REPO}, "html_url": "CI"}
        self.job = {"labels": ["self-hosted", "runner-ci", "hancho-isolated-account"], "conclusion": "success",
                    "steps": [{"name": "Launch Hancho and run hosted tests", "conclusion": "success"}]}

    def mock(self, name):
        patcher = patch(f"mac_mini.{name}")
        self.addCleanup(patcher.stop)
        return patcher.start()

    def test_dirty_checkout_stays_local(self):
        self.output.side_effect = ["?? untracked.swift"]
        with self.assertRaisesRegex(SystemExit, "Commit and push"):
            mac_mini.main()
        self.api.assert_not_called()

    def test_matching_branch_prefix_or_old_commit_is_insufficient(self):
        self.api.return_value = [{"ref": "refs/heads/fix/chat-more", "object": {"sha": "abc"}},
                                 {"ref": "refs/heads/fix/chat", "object": {"sha": "old"}}]
        with self.assertRaisesRegex(SystemExit, "Push HEAD"):
            mac_mini.main()
        self.assertEqual(self.api.call_count, 1)

    def test_joins_active_pr_and_waits_for_its_tests(self):
        self.api.side_effect = [self.refs, {"workflow_runs": [self.run_info]}, {"jobs": [self.job]}]
        mac_mini.main()
        self.assertEqual(self.watch.call_args.args[0][:4], ["gh", "run", "watch", "42"])
        self.assertIn("--exit-status", self.watch.call_args.args[0])
        self.assertEqual(self.api.call_args.args[0], "actions/runs/42/jobs")

    def test_dispatches_instead_of_joining_a_fork_or_finished_run_and_detects_a_race(self):
        runs = [dict(self.run_info, head_repository={"full_name": "fork/hancho"}),
                dict(self.run_info, status="completed")]
        self.api.side_effect = [self.refs, {"workflow_runs": runs}, {"workflow_run_id": 51},
                                dict(self.run_info, id=51, head_sha="changed")]
        with self.assertRaisesRegex(SystemExit, "branch moved"):
            mac_mini.main()
        self.assertEqual(self.api.call_args_list[2].args[0], "actions/workflows/ci.yml/dispatches")
        self.assertEqual(self.api.call_args.args[0], "actions/runs/51")
        self.watch.assert_not_called()

    def test_hosted_build_and_skipped_steps_do_not_count(self):
        jobs = [dict(self.job, labels=["macos-26"]), dict(self.job, steps=[])]
        self.api.side_effect = [self.refs, {"workflow_runs": [self.run_info]}, {"jobs": jobs}]
        with self.assertRaisesRegex(SystemExit, "runner-ci"):
            mac_mini.main()
