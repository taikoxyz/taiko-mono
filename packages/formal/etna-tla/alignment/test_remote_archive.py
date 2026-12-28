"""Check request provenance, independent inputs and retry observations."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import remote_archive as remote
from check import changed
from remote_archive import Row


class RemoteArchiveTests(unittest.TestCase):
    # The competing publication through 2 is absent on the first attempt.
    rows = (
        Row(2, 2, 1, 1, 1, 200, 0, 0, 1, 0, 0, 0, 0, 4, 0, 1),
        Row(2, 2, 2, 1, 1, 0, 0, 0, 1, 1, 1, 1, 1, 4, 0, 0),
        Row(2, 2, 3, 2, 2, 404, 1, 1, 2, 0, 0, 1, 1, 4, 0, 0),
        Row(2, 2, 4, 2, 3, 200, 1, 1, 2, 0, 0, 1, 1, 4, 0, 1),
        Row(2, 2, 5, 2, 3, 0, 1, 1, 2, 1, 2, 2, 2, 4, 0, 0),
        Row(2, 2, 6, 3, 4, 200, 1, 2, 4, 0, 0, 2, 2, 4, 0, 1),
        Row(2, 2, 7, 3, 4, 0, 1, 2, 4, 3, 2, 2, 2, 4, 0, 0),
        Row(2, 2, 8, 3, 4, 0, 1, 2, 4, 3, 3, 3, 3, 4, 0, 0),
        Row(2, 2, 9, 3, 4, 0, 1, 2, 4, 3, 4, 4, 4, 4, 123, 0),
    )

    def test_only_schedule_inputs_cross_the_boundary(self):
        self.assertEqual(remote.EXPORT, {(2, 2), (3, 3)})
        self.assertEqual(remote.NATIVE, {(2, 3), (3, 2)})
        key = (2, 2)
        for rows in (self.rows, changed(self.rows, 2, status=200, head=2)):
            self.assertEqual(remote.actions(remote.index([rows], {key})), [key])
        for traces in ([], [()], [self.rows[:-1]], [self.rows, self.rows],
                       [(self.rows[0]._replace(step=3), *self.rows[1:])],
                       [changed(self.rows, 3, gap=3)]):
            with self.subTest(traces=traces), self.assertRaises(SystemExit):
                remote.index(traces, {key})

    def test_observed_hash_order_must_match_the_mined_versions(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "22").mkdir()
            versions = ["0x" + str(i) * 64 for i in range(1, 4)]
            (root / "22" / "versions.json").write_text(json.dumps(versions))
            requests = [(f"/22/blobs/{versions[i]}", status, versions[i] if status == 200 else None)
                        for i, status in [(0, 200), (1, 404), (1, 200), (2, 200)]]
            logs = {(2, 2): self.rows}
            remote.audit(root, requests, logs)
            for actual in ([], requests[1:], requests + requests[-1:], requests[::-1],
                           requests[:1] + requests[2:], [requests[0], *requests[2:], requests[1]],
                           [requests[0], requests[2], *requests[2:]],
                           [requests[0], (requests[3][0], 404), *requests[2:]]):
                with self.subTest(actual=actual), self.assertRaises(SystemExit):
                    remote.audit(root, actual, logs)

    def test_http_200_can_return_an_earlier_publication(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "32").mkdir()
            versions = ["0x" + str(i) * 64 for i in range(1, 4)]
            (root / "32" / "versions.json").write_text(json.dumps(versions))
            path = f"/32/blobs/{versions[1]}"
            row = self.rows[3]._replace(rival=3)
            logs = {(3, 2): (row._replace(accepted=0), row)}
            requests = [(path, 200, versions[0]), (path, 200, versions[1])]
            remote.audit(root, requests, logs)
            for actual in (requests[::-1], requests[1:] * 2, requests[:1] * 2):
                with self.assertRaises(SystemExit):
                    remote.audit(root, actual, logs)

    def test_controls_preserve_the_following_recovery(self):
        r = self.rows
        controls = list(remote.controls({(2, 2): r}))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertNotIn(r, controls)
        for bad in (changed(r, 2, status=200), changed(r, 2, head=2), changed(r, 2, calls=2),
                    changed(r, 6, calls=3), changed(r, balance=246)):
            self.assertIn(bad, controls)
        for i in range(len(r)):
            self.assertIn(r[:i] + r[i + 1:], controls)
