"""STATEMENTS.html shows every reviewed statement as written and links names to the right cards.

Runs from a built package, like its gate, and checks the part of that package.
"""
from collections import Counter
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
from textwrap import dedent
import unittest

ROOT = Path.cwd()
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import statements_page  # noqa: E402


def plain(text):
    """`text` without spaces and Markdown, to compare a source with what a card shows of it."""
    return re.sub(r'\]\([^)]*\)|^ *(?:-|\d\.) |[\s`*_\\|·\[\]]', '', text, flags=re.M)


class Cards(HTMLParser):
    """Ids, link targets, the text, code spans and Lean code by card, and (target, text) of the links in code."""

    def __init__(self, page):
        super().__init__()
        self.ids, self.links, self.code, self.code_links = [], [], {}, []
        self.text, self.spans, self.in_span = {'': ''}, {'': []}, False
        self.card, self.link, self.in_code = '', None, False
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.append(attrs['id'])
        if tag in ('article', 'section'):
            self.card = attrs['id']
            self.text[self.card], self.spans[self.card] = '', []
        if tag == 'code':
            self.in_span = True
            self.spans[self.card].append('')
        if tag == 'pre':
            self.in_code, self.code[self.card] = True, ''
        if tag == 'a':
            self.links.append(attrs['href'])
            self.link = [attrs.get('data-f') or attrs['href'][1:], '']

    def handle_data(self, data):
        self.text[self.card] += data
        if self.in_span:
            self.spans[self.card][-1] += data
        if self.in_code:
            self.code[self.card] += data
        if self.link:
            self.link[1] += data

    def handle_endtag(self, tag):
        if tag == 'a':
            if self.in_code:
                self.code_links.append(self.link)
            self.link = None
        if tag == 'code':
            self.in_span = False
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

    def test_lean_cards_show_the_docstring_and_code_of_their_declaration(self):
        line = re.compile(r'^(?:(end\b)|(?:namespace|section|mutual)\b *(\S*)|(?:/--((?:(?!-/).)*)-/\s+)?'
                          rf'((?:@\[\w+\] )?({statements_page.KINDS}) (\S+)))', re.S | re.M)
        written, expected, scope = {}, set(), []
        for _, path in statements_page.lean_files(ROOT):
            text = path.read_text()
            for match in line.finditer(text):
                end, opened, doc, code, kind, name = match.groups()
                if end:
                    scope.pop()
                elif code:
                    card = self.package.ident('.'.join([*filter(None, scope), name]))
                    written[card] = doc or '', text[match.start(4):], kind
                    if doc or kind != 'theorem':  # a theorem without a docstring is a step of a proof
                        expected.add(card)
                else:
                    scope.append(opened)
        expected -= set(map(self.package.ident, self.package.headlines))  # their statements have the cards
        shown = {card: code for card, code in self.cards.code.items() if card in written}
        self.assertEqual(set(shown), expected)
        for card, code in shown.items():
            doc, source, kind = written[card]
            self.assertTrue(source.startswith(code), card)
            self.assertRegex(source[len(code):], r'\A(?:\s*:=|\n\s*\|)' if kind == 'theorem'
                             else r'\A\s*(?:\Z|\n\S)', card)
            self.assertIn(plain(doc) + plain(code), plain(self.cards.text[card]), card)

    @unittest.skipUnless(ROOT.name == 'etna', 'only the Etna package has a specification')
    def test_rule_cards_show_the_specification_and_the_evidence(self):
        check, config, written = self.package.check, self.package.config, {}
        spec = check.pinned(config, check.SPEC)
        for line in spec.splitlines():
            _, *parts = check.INLINE_MARKER.split(line.replace(r'\|', '|'))  # `\|` is a pipe in a table
            written |= zip(parts[::2], parts[1::2])
        for block in re.findall(r'^ *```\w*\n(.*?)^ *```', spec, re.S | re.M):
            _, *parts = check.CODE_MARKER.split(block)
            written |= {rule: f'`{dedent(text.strip(chr(10)).split(chr(10) * 2)[0])}`'
                        for rule, text in zip(parts[::2], parts[1::2])}
        self.assertEqual(set(written), set(self.package.rules))
        for rule, text in written.items():
            row, evidence = self.package.rules[rule], config['evidence'].get(rule)
            label = (statements_page.STATUS[evidence['status'] if evidence else 'deferred'] if row['type'] == 'rule'
                     else row['type'].capitalize() + ', does not bind')
            proved = ('What is proved' + evidence['reason'] + 'Theorems'
                      + ''.join(name.split('.')[-1] for name in evidence['theorems'])) if evidence else ''
            self.assertEqual(plain(self.cards.text[rule]),
                             ''.join(map(plain, (rule, row['title'], label, text, proved))), rule)
            self.assertEqual(self.cards.spans[rule], re.findall('`([^`]+)`', row['title'] + text + proved), rule)
        assumed = {key: plain(key + text) for key, text in config['boundaries'].items()}
        for key, text in config['boundaries'].items():
            self.assertIn(plain(key + 'Assumption' + text), plain(self.cards.text[f'etna-assumption-{key}']), key)
        for claim in config['claims'].values():
            basis = plain('Proved by' + statements_page.short(claim['theorem']) + 'Assumptions')
            self.assertIn(basis + ''.join(map(assumed.get, claim['assumptions'])) + plain('Spec rules'),
                          plain(self.cards.text[self.package.ident(claim['statement'])]), claim['statement'])

    def test_a_statement_ends_where_its_proof_starts(self):
        for statement in ('theorem t (h : a (b := 1)) : { x with y := 2 } = z',
                          'theorem t (x : Nat) :\n    let y := x + 1\n    x < y'):
            for proof in (' := by simp', ' := by\n  let z := 1\n  simp',
                          '\n  | [] => trivial\n  | x :: xs => by simp'):
                code = statement + proof
                self.assertEqual(code[:statements_page.signature_end(code)].rstrip(), statement)


if __name__ == '__main__':
    unittest.main()
