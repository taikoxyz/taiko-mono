"""The real provider must supply both task outcomes and the complete retry range."""

import unittest
from unittest.mock import patch

import proof_pair as pair
import publication


class PairTests(unittest.TestCase):
    rows = tuple(pair.Row(*values) for values in (
        (1, 1, 1, 0, 12, 3, 0, 0, 12, 0, 0, 0, 0, 0),
        (1, 1, 2, 0, 12, 3, 1, 0, 12, 0, 0, 0, 0, 0),
        (1, 1, 3, 0, 12, 3, 1, 2, 12, 1, 5, 0, 6, 2),
        (1, 1, 4, 0, 12, 0, 0, 0, 0, 1, 0, 0, 6, 0),
        (1, 1, 5, 0, 12, 3, 3, 0, 0, 0, 3, 1, 12, 1),
    ))

    def test_controls_include_early_send_and_truncated_retry(self):
        logs = {(1, 1): self.rows}
        bad = set(pair.controls(logs))
        self.assertIn(self.rows[:1] + (self.rows[1]._replace(sends=1),) + self.rows[2:], bad)
        self.assertIn(self.rows[:-1] + (self.rows[-1]._replace(p=6, reads=6),), bad)
        self.assertIn(self.rows[:-1] + (self.rows[-1]._replace(posted=2),), bad)
        self.assertIn(self.rows[:2] + (self.rows[2]._replace(provider=3),) + self.rows[3:], bad)
        self.assertIn(self.rows[:3] + self.rows[4:], bad)
        self.assertNotIn(self.rows, bad)

    @patch.dict(publication.os.environ, {"HTTP_PROXY": "http://127.0.0.1:1", "NO_PROXY": "", "no_proxy": ""})
    @patch("publication.run")
    def test_http_fixture_bypasses_environment_proxies(self, run):
        publication.lander("sample", "proof_pair", None)
        env = run.call_args.kwargs["env"]
        self.assertEqual((env["no_proxy"], env["NO_PROXY"]), ("127.0.0.1", "127.0.0.1"))
        self.assertEqual(publication.os.environ["NO_PROXY"], "")

    def test_each_input_has_one_complete_execution(self):
        key = {(1, 1)}
        self.assertEqual(pair.index([self.rows], key), {(1, 1): self.rows})
        for logs in ([], [self.rows, self.rows], [self.rows[:-1]],
                     [self.rows[:1] + self.rows[2:]],
                     [self.rows[:1] + (self.rows[1]._replace(first=2),) + self.rows[2:]]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                pair.index(logs, key)

    def test_only_scenario_and_response_order_reach_the_server(self):
        self.assertEqual(pair.actions({(1, 1): self.rows}), [(1, 1)])
        self.assertEqual(pair.actions({(1, 1): (self.rows[0]._replace(held=5),)}), [(1, 1)])
        self.assertEqual(pair.DRIVEN | pair.NATIVE,
                         {(mode, first) for mode in range(7) for first in (1, 2)} | {(7, 1)})
        self.assertTrue(pair.DRIVEN.isdisjoint(pair.NATIVE))
