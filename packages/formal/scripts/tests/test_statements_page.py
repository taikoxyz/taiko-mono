"""The page shows a theorem's whole statement, and its links lead to one place each."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import statements_page  # noqa: E402


class StatementsPageTests(unittest.TestCase):
    def test_a_statement_ends_where_its_proof_starts(self):
        for statement in ('theorem t (h : a (b := 1)) : { x with y := 2 } = z',
                          'theorem t : { x with y := (f 2), w := 3 } = z',
                          'theorem t (x : Nat) :\n    let y := x + 1\n    x < y'):
            for proof in (' := by simp', ' := by\n  let z := 1\n  simp',
                          '\n  | [] => trivial\n  | x :: xs => by simp'):
                code = statement + proof
                self.assertEqual(code[:statements_page.signature_end(code)].rstrip(), statement)

    def test_links_need_one_target(self):
        page = '<article class="card" id="a">{}</article><section class="part" id="b"></section>'
        self.assertEqual(statements_page.broken_links(page.format('<a href="#b">b</a>')), [])
        self.assertEqual(statements_page.broken_links(page.format('<a href="#c">c</a>')), ['c'])
        self.assertEqual(statements_page.broken_links(page.format('') * 2), ['a', 'b'])


if __name__ == '__main__':
    unittest.main()
