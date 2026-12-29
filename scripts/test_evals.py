import json
import unittest
from unittest.mock import patch

from evals import compare


def row(text="", **kwargs):
    return json.dumps({"message": {"content": text}, "done": False, **kwargs})


class StreamTests(unittest.TestCase):
    def test_visible_text_excludes_empty_events_and_final_bookkeeping(self):
        lines = [row(), row("Hello"), row(" there"), row("!"),
                 row(done=True, done_reason="length", eval_count=3, prompt_eval_count=7)]
        with patch.object(compare, "LIMIT", 3), patch.object(compare, "clock", side_effect=[2, 3, 5, 8, 20]):
            result = compare.stream(lines, 1)
        self.assertEqual(result, dict(ttftNs=2, generationNs=5, chunks=3, input=7, output=3))

    def test_incomparable_streams_fail_the_run(self):
        done = row(done=True, done_reason="length", eval_count=2, prompt_eval_count=7)
        with patch.object(compare, "LIMIT", 2):
            for lines in [
                [row("Hello"), row(" there")],
                [row(" "), row("Hi"), done],
                [row("Hi"), done],
                [row("Hi"), row("!"), done.replace("length", "stop")],
                [row("Hi"), row("!"), done.replace('"eval_count": 2', '"eval_count": 1')],
                [json.dumps({"message": {"thinking": "Reasoning"}})],
                [json.dumps({"error": "interrupted"})],
            ]:
                with self.subTest(lines=lines), self.assertRaises(ValueError):
                    compare.stream(lines, 0)
