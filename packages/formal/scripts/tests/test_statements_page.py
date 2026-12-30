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


def words(text):
    return Counter(re.findall(r'\w[\w.-]*\w|\w', text))


class Cards(HTMLParser):
    """Ids and link targets of the page, (target, text) of the links in code, and by card its text, code spans, Lean
    code, the cards that this code links to, and its rows as [name, text]."""

    def __init__(self, page):
        super().__init__()
        self.ids, self.links, self.code_links = [], [], []
        self.text, self.spans, self.code, self.uses, self.rows = {'': ''}, {'': []}, {}, {}, {'': []}
        self.card, self.link, self.in_span, self.in_code, self.cell = '', None, False, False, None
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.append(attrs['id'])
        if tag in ('article', 'section'):
            self.card = attrs['id']
            self.text[self.card], self.spans[self.card], self.rows[self.card] = '', [], []
        if tag == 'code':
            self.in_span = True
            self.spans[self.card].append('')
        if tag == 'pre':
            self.in_code, self.code[self.card], self.uses[self.card] = True, '', set()
        if tag == 'a':
            self.links.append(attrs['href'])
            self.link = [attrs.get('data-f') or attrs['href'][1:], '']
            if self.in_code:
                self.uses[self.card].add(attrs['href'][1:])
        if tag == 'dt':
            self.rows[self.card].append(['', ''])
        if tag in ('dt', 'dd'):
            self.cell = ('dt', 'dd').index(tag)

    def handle_data(self, data):
        self.text[self.card] += data
        if self.in_span:
            self.spans[self.card][-1] += data
        if self.in_code:
            self.code[self.card] += data
        if self.link:
            self.link[1] += data
        if self.cell is not None:
            self.rows[self.card][-1][self.cell] += data

    def handle_endtag(self, tag):
        if tag == 'a':
            if self.in_code:
                self.code_links.append(self.link)
            self.link = None
        if tag == 'code':
            self.in_span = False
        if tag == 'pre':
            self.in_code = False
        if tag in ('a', 'summary', 'details') and self.cell:
            self.rows[self.card][-1][1] += ' '
        if tag == 'dl':
            self.cell = None


class StatementsPageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.package = (statements_page.Etna if ROOT.name == 'etna' else statements_page.Package)(ROOT)
        cls.cards = Cards(cls.package.render())
        cls.lean = set(map(cls.package.ident, cls.package.decls)) & cls.cards.code.keys()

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
        claims = set(map(self.package.ident, self.package.headlines.values()))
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
        named = Counter(card.split('.')[-1] for card in self.lean)
        shown = {card: code for card, code in self.cards.code.items() if card in written}
        self.assertEqual(set(shown), expected)
        for card, code in shown.items():
            doc, source, kind = written[card]
            self.assertTrue(source.startswith(code), card)
            if kind == 'theorem':  # the proof starts after it, and outside brackets it has one `:=` for each `let`
                self.assertRegex(source[len(code):], r'\A(?:\s*:=|\n\s*\|)', card)
                outer, inner = code, None
                while outer != inner:
                    inner, outer = outer, re.sub(r'[(\[{⟨][^()\[\]{}⟨⟩]*[)\]}⟩]', '', outer)
                self.assertNotRegex(outer, r'[()\[\]{}⟨⟩]', card)
                self.assertEqual(outer.count(':='), len(re.findall(r'\blet\b', outer)), card)
            else:  # it ends where the next command starts
                self.assertRegex(source[len(code):], r'\A\s*(?:\Z|\n(?:/-|@\[|(?:private|end|namespace|section|mutual|'
                                 rf'{statements_page.KINDS})\b))', card)
            types = set(re.findall(r'\b[A-Z]\w*\b(?!\.)', re.sub(r'/-.*?-/|--[^\n]*', '', code, flags=re.S)))
            linked = {target.split('.')[-1] for target in self.cards.uses[card] | {card}}
            self.assertEqual({name for name in types - linked if named[name] == 1}, set(), card)
            _, *path, title = card.split('.')
            label = 'Theorem' if kind == 'theorem' else kind.capitalize()
            header = title + 'Headline claim' if card in claims else title + label + '.'.join(path)
            self.assertEqual(plain(self.cards.text[card]), ''.join(map(plain, (
                header, doc, code, *(name + text for name, text in self.cards.rows[card])))), card)

    def test_card_rows_follow_from_the_configuration_and_the_links_in_code(self):
        config, ident = self.package.config, self.package.ident
        claims = {ident(claim['statement']): claim for claim in config['claims'].values()}
        theorems, etna = set(map(ident, self.package.theorems)), ROOT.name == 'etna'
        cited = {}
        for rule, evidence in config.get('evidence', {}).items():
            for theorem in evidence['theorems']:
                cited.setdefault(ident(theorem), []).append(rule)
        rests = {}
        for card in claims:
            seen, todo = set(), [card]
            while todo:
                new = self.cards.uses.get(todo.pop(), set()) - seen - {card}
                seen |= new
                todo += new
            rests[card] = seen

        def names(cards):
            return ' '.join(card.split('.')[-1] for card in cards)

        for card in self.lean:
            if card in claims:
                claim, proof = claims[card], ident(claims[card]['theorem'])
                expected = {'Proved by': proof.split('.', 1)[1],
                            'Rests on': f'{len(rests[card])} definitions {names(rests[card])}'}
                if etna:
                    expected['Assumptions'] = ' '.join(f'{key} {config["boundaries"][key]}'
                                                       for key in claim['assumptions'])
                    expected['Spec rules'] = ' '.join(cited[proof])
                else:
                    expected['Spec sections'] = ' '.join(section['heading'] for section in claim['sections'])
            elif card in theorems:
                expected = {'Spec rules': ' '.join(cited[card])} if card in cited else {}
            else:
                users = [claim for claim in claims if card in rests[claim]]
                expected = {'Used by claims': names(users)} if users else {}
            self.assertEqual({name: words(text) for name, text in self.cards.rows[card]},
                             {name: words(text) for name, text in expected.items()}, card)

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
        for key, text in config['boundaries'].items():
            users = ''.join(claim['statement'].split('.')[-1] for claim in config['claims'].values()
                            if key in claim['assumptions'])
            self.assertEqual(plain(self.cards.text[f'etna-assumption-{key}']),
                             plain(f'{key} Assumption {text} Used by claims {users}'), key)

    def test_introductions_limits_shared_variables_and_counts_are_complete(self):
        config, text = self.package.config, {card: plain(text) for card, text in self.cards.text.items()}
        for key, title in (('exclusions', 'Outside the claims'), ('drift', 'Differences from the specification text')):
            if key in config:
                self.assertEqual(text[f'{ROOT.name}-{key}'], plain(title + ''.join(config[key])), key)
        introduction = plain(self.package.intro)
        self.assertTrue(introduction)
        self.assertTrue(any(introduction in plain(path.read_text()) for path in (
            ROOT/'README.md', *ROOT.glob('*Statements/Claims.lean'))))
        for module, path in statements_page.lean_files(ROOT):
            source, file = path.read_text(), path.relative_to(ROOT).as_posix()
            notes = re.search(r'/-!\s*(?:# [^\n]*)?(.*?)-/', source, re.S)
            shared = re.findall(r'^variable .*?(?=\n\S|\n\n)', source, re.S | re.M)
            for kind in ('claims', 'model', 'theorems'):
                expected = (path.stem + file + (notes[1] if notes and kind == 'model' else '')
                            + ('Shared by the declarations below: ' if shared else '') + '\n'.join(shared))
                group = f'{ROOT.name}-{kind}-{module}'
                self.assertEqual(text.get(group, plain(expected)), plain(expected), group)
        claims, theorems = len(config['claims']), len(self.lean & set(map(self.package.ident, self.package.theorems)))
        figures = (f'{claims} headline claims {theorems + claims} theorems '
                   f'{len(self.lean) - theorems - claims} definitions')
        if ROOT.name == 'etna':
            spec = self.package.check.pinned(config, self.package.check.SPEC)
            headings = {plain(re.sub(r'^#+ (?:Appendix )?([\w.]+?)[.:]? ', r'\1 ', line))
                        for line in spec.splitlines() if line.startswith('#')}
            sections = {}
            for rule, row in self.package.rules.items():
                self.assertIn(text[f'etna-spec-{row["section"]}'], headings)
                if row['type'] == 'rule':
                    status = config['evidence'].get(rule, {}).get('status', 'deferred')
                    sections.setdefault(row['section'], Counter())[status] += 1
            total = sum(sections.values(), Counter())
            key = ''.join(f'{label} {total[status]}' for status, label in statements_page.STATUS.items())
            overview = ''.join(f'{text[f"etna-spec-{section}"]} {count.total() - count["deferred"]} of {count.total()}'
                               for section, count in sections.items())
            self.assertTrue(text['etna-rules'].endswith(plain(key + overview)))
            figures += f'{total["partial"]} of {total.total()} spec rules partly proved'
        self.assertEqual(text[ROOT.name], plain(self.package.title + self.package.intro + figures))

    def test_a_statement_ends_where_its_proof_starts(self):
        for statement in ('theorem t (h : a (b := 1)) : { x with y := 2 } = z',
                          'theorem t : { x with y := (f 2), w := 3 } = z',
                          'theorem t (x : Nat) :\n    let y := x + 1\n    x < y'):
            for proof in (' := by simp', ' := by\n  let z := 1\n  simp',
                          '\n  | [] => trivial\n  | x :: xs => by simp'):
                code = statement + proof
                self.assertEqual(code[:statements_page.signature_end(code)].rstrip(), statement)


if __name__ == '__main__':
    unittest.main()
