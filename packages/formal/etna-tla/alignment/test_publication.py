"""Pin the lander replay boundary and require a full payload after overlap."""

import json
import unittest
from pathlib import Path

import publication


class PublicationTests(unittest.TestCase):
    first = publication.Row(5, 1, 15, 0, 0, 3, 100, 100, 10, 1, 1, 100, 110, 10, 20, 2, 9, 15, 2, 6, 100, 20, 20, 21)
    retry = publication.Row(5, 2, 15, 105, 0, 0, 105, 105, 0, 0, 1, 100, 110, 10, 20, 2, 9, 15, 0, 3, 110, 22, 20, 23)

    def test_only_environment_inputs_cross_to_the_lander(self):
        rows = (self.first, self.retry)
        modified = tuple(row._replace(**{k: 99 for k in row._fields[6:]}) for row in rows)
        actions = publication.actions({(5, 1, 2): rows})
        self.assertEqual(actions, [[(5, 1, 15, 0, 0, 3), (5, 2, 15, 105, 0, 0)]])
        self.assertEqual(actions, publication.actions({(5, 1, 2): modified}))

    def test_uses_one_staged_test_and_requires_worktree_identity(self):
        workspace = Path("sample").resolve()
        marker = f"ETNA-WORKSPACE {workspace}"
        success = "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured"
        payload = f"ETNA {json.dumps([self.first, self.retry])}"
        output = "\n".join([marker, payload, success])
        self.assertEqual(publication.parse(output, workspace), [(self.first, self.retry)])
        for bad in (output.replace(marker, ""), output.replace(marker, marker + "-old"),
                    marker + "\n" + output, output.replace(success, ""), output.replace("1 passed", "0 passed"),
                    output.replace("105", "true"), output.replace(payload, "ETNA [[1, 2]]")):
            with self.subTest(output=bad), self.assertRaises(SystemExit):
                publication.parse(bad, workspace)

    def test_retry_controls_include_a_plausible_but_truncated_job(self):
        logs = {(5, 1, 2): (self.first, self.retry)}
        bad = set(publication.controls(logs))
        suffix = self.retry._replace(p=105, blocks=5, txs=10, blobs=1, cuts=4)
        self.assertIn((self.first, suffix), bad)
        self.assertIn((self.first, self.retry._replace(proofs=1)), bad)
        self.assertIn((self.first, self.retry._replace(reads=10)), bad)
        self.assertIn((self.first, self.retry._replace(job_l1=21)), bad)
        self.assertNotIn((self.first, self.retry), bad)
