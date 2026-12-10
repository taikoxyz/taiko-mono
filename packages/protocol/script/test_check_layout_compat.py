#!/usr/bin/env python3
"""Unit tests for check_layout_compat.py. Run: python3 script/test_check_layout_compat.py"""

import unittest

from check_layout_compat import compare, parse


def layout(*rows):
    return parse(
        "\n".join(
            f"//   {n:30} | {t:50} | Slot: {s:<4} | Offset: {o:<4} | Bytes: {b:<4}" for n, t, s, o, b in rows
        )
    )


BASE = layout(
    ("_owner", "address", 0, 0, 20),
    ("_paused", "bool", 0, 20, 1),
    ("_balances", "mapping(address => uint256)", 1, 0, 32),
    ("__gap", "uint256[48]", 2, 0, 1536),
    ("_last", "uint256", 50, 0, 32),
)


class Compare(unittest.TestCase):
    def test_parse_reads_generated_rows(self):
        self.assertEqual(len(BASE), 5)
        self.assertEqual(BASE[3].name, "__gap")
        self.assertEqual(BASE[1].start, 20)

    def test_unchanged_layout_passes(self):
        self.assertEqual(compare(BASE, BASE), ([], []))

    def test_append_and_take_from_gap_pass(self):
        head = layout(
            ("_owner", "address", 0, 0, 20),
            ("_paused", "bool", 0, 20, 1),
            ("_flag", "bool", 0, 21, 1),
            ("_balances", "mapping(address => uint256)", 1, 0, 32),
            ("_newVar", "uint256", 2, 0, 32),
            ("__gap", "uint256[47]", 3, 0, 1504),
            ("_last", "uint256", 50, 0, 32),
            ("_appended", "uint256", 51, 0, 32),
        )
        self.assertEqual(compare(BASE, head), ([], []))

    def test_insert_before_existing_state_fails(self):
        head = layout(
            ("_owner", "address", 0, 0, 20),
            ("_paused", "bool", 0, 20, 1),
            ("_inserted", "uint256", 1, 0, 32),
            ("_balances", "mapping(address => uint256)", 2, 0, 32),
            ("__gap", "uint256[47]", 3, 0, 1504),
            ("_last", "uint256", 50, 0, 32),
        )
        errors, _ = compare(BASE, head)
        self.assertEqual(
            errors,
            [
                "`_balances` (mapping(address => uint256)) at slot 1 offset 0 is now _inserted uint256",
                "`_balances` moved from slot 1 offset 0 to slot 2 offset 0",
            ],
        )

    def test_type_change_and_removal_fail(self):
        head = layout(
            ("_owner", "address", 0, 0, 20),
            ("_paused", "uint8", 0, 20, 1),
            ("_balances", "mapping(address => uint256)", 1, 0, 32),
            ("__gap", "uint256[48]", 2, 0, 1536),
        )
        errors, _ = compare(BASE, head)
        self.assertEqual(len(errors), 2)

    def test_rename_is_a_note(self):
        head = [e._replace(name="_deprecatedPaused") if e.name == "_paused" else e for e in BASE]
        self.assertEqual(compare(BASE, head), ([], ["`_paused` renamed to `_deprecatedPaused` at slot 0 offset 20"]))

    def test_swapping_two_fields_of_one_type_fails(self):
        base = layout(("_a", "uint256", 0, 0, 32), ("_b", "uint256", 1, 0, 32))
        head = layout(("_b", "uint256", 0, 0, 32), ("_a", "uint256", 1, 0, 32))
        self.assertEqual(
            compare(base, head),
            (
                [
                    "`_b` moved from slot 1 offset 0 to slot 0 offset 0",
                    "`_a` moved from slot 0 offset 0 to slot 1 offset 0",
                ],
                [],
            ),
        )

    def test_insert_into_a_packed_slot_fails(self):
        # `_flag` declared before `_paused` takes its bytes; `_paused` moves one byte up.
        head = layout(
            ("_owner", "address", 0, 0, 20),
            ("_flag", "bool", 0, 20, 1),
            ("_paused", "bool", 0, 21, 1),
            ("_balances", "mapping(address => uint256)", 1, 0, 32),
            ("__gap", "uint256[48]", 2, 0, 1536),
            ("_last", "uint256", 50, 0, 32),
        )
        errors, _ = compare(BASE, head)
        self.assertEqual(errors, ["`_paused` moved from slot 0 offset 20 to slot 0 offset 21"])

    def test_new_entry_overlapping_kept_bytes_fails(self):
        head = [e for e in BASE if e.name != "_last"] + layout(("_wide", "uint256[2]", 49, 0, 64))
        errors, _ = compare(BASE, head)
        self.assertIn("new `_wide` (uint256[2]) at slot 49 offset 0 overlaps `_last` at slot 50 offset 0", errors)


if __name__ == "__main__":
    unittest.main()
