"""Exercise the order and completeness of L1 and validator observations."""

import json
import unittest
from pathlib import Path
from unittest.mock import patch

import recovery_branch as branch
import recovery_views as views


def sample(count, replace, restart):
    # Keep source steps separate from the combined observation number.
    def peer(i, c):
        return views.Row(count, replace, restart, i, 0, c, 4, c, c+4, 9, 8, 4,
                         8, 8, 4, c+4, 0, 0, 0, 0)
    slots = [[2, 0, 0, 0, 5, 5], [3, 1, 1, 3, 6, 5]]
    if replace:
        slots += [[3, 1, 2, 0, 5, 5], [4, 2, 2, 4, 6, 5],
                  [5, 3, 2, 4, 6, 5], [6, 4, 2, 4, 6, 6]]
    else:
        slots += [[4, 2, 1, 3, 6, 5], [5, 3, 1, 3, 6, 6]]
    # The stub supplies only the history shape. TLC checks the later peer states.
    live = tuple(peer(i, min(i+4, 6)) for i in range(5+count+replace+2*restart))
    return live, [[*s, *peer(2 if s[5] == 5 else 1+count, s[5])] for s in slots]


def marker(rows):
    return "ETNA-SLOTS " + json.dumps(rows)


class BranchTests(unittest.TestCase):
    def test_keep_raw_state_and_same_height_replacement_in_order(self):
        live, slots = sample(1, 1, 1)
        rows = branch.weave(marker(slots), live)
        self.assertEqual([r.step for r in rows], list(range(15)))
        self.assertEqual([r.view_step for r in rows if not r.slot], list(range(9)))
        self.assertEqual([r[6:12] for r in rows if r.slot], [tuple(s[:6]) for s in slots])
        self.assertEqual([r.tip for r in rows if r.slot], [9, 9, 9, 9, 9, 10])
        self.assertEqual([r.slot for r in rows], [0, 0]+[1]*6+[0]*7)
        # Never reconstruct the node measurement from the Inbox reading.
        slots[4][-1] = 31
        self.assertEqual(branch.weave(marker(slots), live)[6].info, 31)

    def test_reject_incomplete_malformed_and_out_of_position_samples(self):
        live, slots = sample(1, 1, 0)
        for bad in ("", marker([]), marker(slots) + "\n" + marker(slots), "ETNA-SLOTS {",
                    marker([s[:6] for s in slots]), marker(slots + slots[:1])):
            with self.assertRaises(SystemExit):
                branch.weave(bad, live)
        for i, s in enumerate(slots):
            for wrong in ([], [[False if n == 0 else n for n in s]],
                          [[*s[:9], 1, *s[10:]]], [[*s[:7], 0, *s[8:]]]):
                with self.subTest(i=i), self.assertRaises(SystemExit):
                    branch.weave(marker(slots[:i]+wrong+slots[i+1:]), live)

    def test_release_b_separates_nonfinal_slots_from_the_final_slot(self):
        for replace in (0, 1):
            live, slots = sample(2, replace, 0)
            got = branch.weave(marker(slots), live)
            pos = 4 + 2*replace
            self.assertEqual([(r.slot, r.view_step) for r in got[pos:pos+4]],
                             [(1, 2), (0, 2), (1, 3), (0, 3)])
            for i in (-1, -2):
                wrong = [list(row) for row in slots]
                wrong[i][9] = 5-wrong[i][9]
                with self.assertRaises(SystemExit):
                    branch.weave(marker(wrong), live)

    def test_export_grid_detects_omissions_and_changed_step_source(self):
        traces = []
        for plan in branch.NATIVE:
            live, slots = sample(*plan)
            traces.append(branch.weave(marker(slots), live))
        logs = branch.index(traces)
        self.assertEqual(sum(map(len, logs.values())), 104)
        self.assertEqual(len(set(branch.controls(logs))), 2704)
        for rows in traces:
            others = [t for t in traces if t != rows]
            with self.assertRaises(SystemExit):
                branch.index(others)
            for i, r in enumerate(rows):
                for changed in ((), (r._replace(slot=1-r.slot),), (r._replace(view_step=r.view_step+1),)):
                    with self.assertRaises(SystemExit):
                        branch.index(others+[rows[:i]+changed+rows[i+1:]])

    def test_exchange_validators_and_send_only_scenario_choices(self):
        for plan, native in branch.NATIVE.items():
            live, slots = sample(*plan)
            for driven in (False, True):
                with patch.object(branch, "run_case", return_value=marker(slots)) as run, \
                        patch.object(views, "history", return_value=live) as parse:
                    got = branch.observe(Path("."), None, {}, plan, driven=driven)
                    self.assertEqual(got, branch.weave(marker(slots), live))
                    self.assertEqual(run.call_args.args[-3:],
                                     ("views::branch::driven" if driven else native,
                                      "ETNA_JOINT_INPUTS", list(plan) if driven else None))
                    self.assertEqual(parse.call_args.args[-2:], (plan, driven))
