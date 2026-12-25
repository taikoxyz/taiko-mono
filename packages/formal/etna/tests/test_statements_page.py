"""STATEMENTS.html shows every reviewed statement as written and links names to the right cards."""
from collections import Counter
from html.parser import HTMLParser
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'scripts'))
import statements_page  # noqa: E402


class Cards(HTMLParser):
    """Card ids, link targets, Lean code by card, and (target, text) of the links in code."""

    def __init__(self, page):
        super().__init__()
        self.ids, self.links, self.code, self.code_links = [], [], {}, []
        self.card, self.link, self.in_code = '', None, False
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.append(attrs['id'])
        if tag == 'article':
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
        cls.page = statements_page.Page()
        cls.cards = Cards(cls.page.render())

    def test_every_claim_theorem_assumption_and_live_rule_has_one_card(self):
        config = json.loads((ROOT/'spec-coverage.json').read_text())
        theorems = {t['declaration'] for t in json.loads((ROOT/'manifests/design.json').read_text())['theorems']}
        headline = {claim['theorem'] for claim in config['claims'].values()}
        expected = {statements_page.short(claim['statement']) for claim in config['claims'].values()}
        expected |= {statements_page.short(name) for name in theorems - headline}
        expected |= {f'assumption-{key}' for key in config['boundaries']} | set(self.page.rules)
        counts = Counter(self.cards.ids)
        self.assertEqual({name for name in expected if counts[name] != 1}, set())

    def test_links_lead_to_cards(self):
        local = {link[1:] for link in self.cards.links if link.startswith('#')}
        self.assertEqual(local - set(self.cards.ids), set())
        self.assertEqual([target for target, text in self.cards.code_links
                          if target.split('.')[-1] != text.split('.')[-1]], [])

    def test_lean_code_is_shown_as_written(self):
        sources = '\n'.join(path.read_text() for library in statements_page.LIBRARIES
                            for path in statements_page.GRAPH.library_files(ROOT, library))
        shown = {card: code for card, code in self.cards.code.items() if card not in self.page.rules}
        self.assertGreaterEqual(len(shown), len(self.page.theorems))
        self.assertEqual([card for card, code in shown.items() if code not in sources], [])


if __name__ == '__main__':
    unittest.main()
