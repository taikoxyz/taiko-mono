"""Compare the two CLI polling schedules with the same selected L1 histories."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import recovery_cli as cli
import recovery_reorg as recovery


class RecoveryProcessTests(unittest.TestCase):
    def setUp(self):
        self.model = {}
        for p in [0, 2]:
            key = (p, 2, 0)
            self.model[key] = (
                recovery.Row(*key, 1, p, 1, 1, 1, 1, 0, p, 0, 0, 1, 0, 0, 1, 0, 2, 1, 2),
                recovery.Row(*key, 2, p, 0, 0, 0, 1, 0, p, 0, 0, 1, 0, 0, 1, 0, 1, 1, 7),
            )
        self.client = Path("sample").resolve()

    def output(self, p, hold):
        a = [p, hold, 1, p, 1, 1, p, 0, 0, 0 if hold else 2]
        b = [p, hold, 2, p, 0, 0, p, 0, 0, 1]
        return (f"ETNA-WORKSPACE {self.client / 'bin/client'}\nETNA {json.dumps([a, b])}\n"
                "test result: ok. 1 passed; 0 failed; 0 ignored;")

    def test_only_prefix_and_release_time_are_sent_to_the_process(self):
        def run(client, exe, pins, test, variable, inputs, *, package):
            self.assertEqual((client, test, package), (self.client, "poll_recovery", "bin/client"))
            self.assertEqual(pins["LANDER_RAIKO2_URL"], "invalid")
            self.assertEqual(pins["LANDER_SIGNER_URL"], "invalid")
            self.assertEqual(pins["NO_PROXY"], "127.0.0.1")
            self.assertEqual(pins["no_proxy"], "127.0.0.1")
            self.assertEqual(pins["LANDER_ANVIL_IMAGE"], "local")
            return self.output(*inputs)
        with patch.object(cli, "run_case", side_effect=run) as run_case:
            cli.compare(self.client, "exe", {"LANDER_ANVIL_IMAGE": "local"}, self.model, traces=False)
            self.assertCountEqual([call.args[5] for call in run_case.call_args_list],
                                  [(0, 0), (0, 1), (2, 0), (2, 1)])

    def test_both_views_and_the_poll_disposition_are_observations(self):
        for p, hold in [(0, 0), (0, 1), (2, 0), (2, 1)]:
            good = self.output(p, hold)
            cli.check(good, self.client, self.model[p, 2, 0], hold)
            label, body, result = good.splitlines()
            a, b = json.loads(body.removeprefix("ETNA "))
            for bad in ([b, a], [a], [b], [a, a], [a, b, b]):
                with self.assertRaises(SystemExit):
                    cli.check(f"{label}\nETNA {json.dumps(bad)}\n{result}",
                              self.client, self.model[p, 2, 0], hold)
            for i in (0, 1):
                for j in range(len(a)):
                    rows = [a.copy(), b.copy()]
                    rows[i][j] ^= 1
                    with self.assertRaises(SystemExit):
                        cli.check(f"{label}\nETNA {json.dumps(rows)}\n{result}",
                                  self.client, self.model[p, 2, 0], hold)
            for text in (good + "\n" + body, good.replace("bin/client", "stale"),
                         good.replace("1 passed", "0 passed"), self.output(p, 1-hold)):
                with self.assertRaises(SystemExit):
                    cli.check(text, self.client, self.model[p, 2, 0], hold)

    def test_hold_only_suppresses_the_missing_poll(self):
        a, b = self.model[2, 2, 0]
        for pair in ((a._replace(era=0), b), (a, b._replace(runner=2)), (a, b._replace(auth=1))):
            with self.assertRaises(SystemExit):
                cli.check(self.output(2, 1), self.client, pair, 1)
        with self.assertRaises(SystemExit):
            cli.check(self.output(2, 0), self.client, (a._replace(runner=1), b), 0)

    def test_gate_fails_closed_on_changed_or_duplicated_test_fixture(self):
        with TemporaryDirectory() as tmp:
            source = Path(tmp) / "fixture.rs"
            line = "    let chain = chain.read().await;\n"
            for text in ("", "changed", line * 2):
                source.write_text(text)
                with self.assertRaises(SystemExit):
                    cli.install_gate(source)
                self.assertEqual(source.read_text(), text)
            source.write_text(line)
            cli.install_gate(source)
            self.assertEqual(source.read_text().count("crate::gate("), 1)
            with self.assertRaises(SystemExit):
                cli.install_gate(source)
