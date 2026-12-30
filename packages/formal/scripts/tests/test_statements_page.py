"""STATEMENTS.html shows every reviewed statement as written and links names to the right cards.

Runs from a built package, like its gate, and checks the part of that package.
"""
from collections import Counter
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
import unittest

ROOT = Path.cwd()
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import statements_page  # noqa: E402


class Cards(HTMLParser):
    """Ids, link targets, Lean code by card, and (target, text) of the links in code."""

    def __init__(self, page):
        super().__init__()
        self.ids, self.links, self.code, self.code_links = [], [], {}, []
        self.card, self.link, self.in_code = '', None, False
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.append(attrs['id'])
        if tag in ('article', 'section'):
            self.card = attrs['id']
        if tag == 'pre':
            self.in_code, self.code[self.card] = True, ''
        if tag == 'a':
            self.links.append(attrs['href'])
            self.link = [attrs.get('data-f') or attrs['href'][1:], '']

    def handle_data(self, data):
        if self.in_code:
            self.code[self.card] += data
        if self.link:
            self.link[1] += data

    def handle_endtag(self, tag):
        if tag == 'a':
            if self.in_code:
                self.code_links.append(self.link)
            self.link = None
        if tag == 'pre':
            self.in_code = False


class StatementsPageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.package = (statements_page.Etna if ROOT.name == 'etna' else statements_page.Package)(ROOT)
        cls.cards = Cards(cls.package.render())

    def test_every_claim_theorem_assumption_and_live_rule_has_one_card(self):
        config = json.loads((ROOT/'spec-coverage.json').read_text())
        expected = {claim['statement'] for claim in config['claims'].values()}
        headline = {claim['theorem'] for claim in config['claims'].values()}
        expected |= {name for rule in self.package.rules.values() for name in rule['theorems']} - headline
        expected = {self.package.ident(name) for name in expected}
        expected |= {f'{ROOT.name}-assumption-{key}' for key in config.get('boundaries', ())}
        expected |= set(self.package.rules)
        counts = Counter(self.cards.ids)
        self.assertEqual(expected - set(counts), set())
        self.assertEqual({name for name, count in counts.items() if count > 1}, set())

    def test_links_lead_to_cards_and_files(self):
        local = {link[1:] for link in self.cards.links if link.startswith('#')}
        self.assertEqual(local - set(self.cards.ids), set())
        files = {link for link in self.cards.links if not link.startswith(('#', 'https://'))}
        self.assertEqual({link for link in files if not (statements_page.FORMAL/link).is_file()}, set())
        self.assertEqual([target for target, text in self.cards.code_links
                          if target.split('.')[-1] != text.split('.')[-1]], [])

    def test_lean_code_is_shown_as_written(self):
        sources = '\n'.join(path.read_text() for _, path in statements_page.lean_files(ROOT))
        shown = {card: code for card, code in self.cards.code.items() if card not in self.package.rules}
        self.assertGreaterEqual(len(shown), len(self.package.theorems))
        self.assertEqual([card for card, code in shown.items() if code not in sources], [])

    @unittest.skipUnless(ROOT.name == 'etna', 'only the Etna package has a specification')
    def test_rules_quote_the_code_of_the_specification(self):
        check, code, written = self.package.check, re.compile('`[^`]+`'), {}
        for line in check.pinned(self.package.config, check.SPEC).splitlines():
            _, *parts = check.INLINE_MARKER.split(line.replace(r'\|', '|'))  # `\|` is a pipe in a table
            written |= zip(parts[::2], map(code.findall, parts[1::2]))
        shown = {rule: code.findall(text) for rule, (is_code, text) in self.package.texts.items() if not is_code}
        self.assertEqual(shown, written)

    def test_a_statement_ends_where_its_proof_starts(self):
        for statement in ('theorem t (h : a (b := 1)) : { x with y := 2 } = z',
                          'theorem t (x : Nat) :\n    let y := x + 1\n    x < y'):
            for proof in (' := by simp', ' := by\n  let z := 1\n  simp',
                          '\n  | [] => trivial\n  | x :: xs => by simp'):
                code = statement + proof
                self.assertEqual(code[:statements_page.signature_end(code)].rstrip(), statement)


if __name__ == '__main__':
    unittest.main()
