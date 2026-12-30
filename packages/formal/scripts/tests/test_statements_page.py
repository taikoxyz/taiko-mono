"""STATEMENTS.html shows every reviewed statement as written and links names to the right cards.

Runs from a built package, like its gate, and checks the part of that package. The expected content comes from the Lean
files, their `.ilean` indexes, the READMEs, `spec-coverage.json` and the specification, and never from the generator.
"""
from collections import Counter
from html.parser import HTMLParser
from itertools import accumulate
import json
from pathlib import Path
import re
import sys
from textwrap import dedent
import unittest

ROOT = Path.cwd()
ETNA = ROOT.name == 'etna'
sys.path[:0] = [str(Path(__file__).resolve().parents[1]), str(ROOT/'scripts')]
import statements_page  # noqa: E402
if ETNA:
    import check  # noqa: E402

TITLES = {'etna': 'Etna design', 'derivation': 'Unzen derivation', 'zk-gas': 'Unzen zk gas'}
KINDS = 'theorem|def|abbrev|structure|inductive|class|instance'
STATUS = {'partial': 'Partly proved', 'supporting': 'Supporting check', 'deferred': 'Not covered'}


def ident(name):
    return f'{ROOT.name}.' + re.sub(r'^(Etna\.Design|TaikoSpec(\.Derivation|\.ZkGas)?)\.', '', name)


def lean_files():
    return [path for library in ('Model', 'Statements', 'Proofs')
            for path in sorted(ROOT.glob(f'*{library}/**/*.lean'))]


def declarations():
    """The docstring, the source from the code on, the kind and the file of every public declaration, by card."""
    line = re.compile(r'^(?:(end\b)|(?:namespace|section|mutual)\b *(\S*)|(?:/--((?:(?!-/).)*)-/\s+)?'
                      rf'((?:@\[\w+\] )?({KINDS}) (\S+)))', re.S | re.M)
    found, scope = {}, []
    for path in lean_files():
        text = path.read_text()
        for match in line.finditer(text):
            end, opened, doc, code, kind, name = match.groups()
            if end:
                scope.pop()
            elif code:
                found[ident('.'.join([*filter(None, scope), name]))] = doc or '', text[match.start(4):], kind, path
            else:
                scope.append(opened)
    return found


def plain(text):
    """`text` without spaces and Markdown, to compare a source with what a card shows of it."""
    return re.sub(r'\]\([^)]*\)|^ *(?:-|\d\.) |[\s`*_\\|·\[\]]', '', text, flags=re.M)


def words(text):
    return Counter(re.findall(r'\w[\w.-]*\w|\w', text))


class Cards(HTMLParser):
    """Ids and link targets of the page, (card, name, text) of each link, and by card its text, code spans, Lean code,
    the cards that this code links to, and its rows as [name, text]."""

    def __init__(self, page):
        super().__init__()
        self.ids, self.links, self.named = [], [], []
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
            self.link = [attrs['href'][1:], attrs.get('data-f') or attrs['href'][1:], '']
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
            self.link[2] += data
        if self.cell is not None:
            self.rows[self.card][-1][self.cell] += data

    def handle_endtag(self, tag):
        if tag == 'a':
            self.named.append(self.link)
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
        cls.cards = Cards((statements_page.Etna if ETNA else statements_page.Package)(ROOT).render())
        cls.config = json.loads((ROOT/'spec-coverage.json').read_text())
        cls.rules = check.rules(ROOT) if ETNA else {}
        cls.claims = {ident(claim['statement']): claim for claim in cls.config['claims'].values()}
        cls.written = declarations()
        cls.lean = {card: code for card, code in cls.cards.code.items() if card in cls.written}

    def test_every_declaration_assumption_and_live_rule_has_one_card(self):
        # A theorem without a docstring is a step of a proof, and the card of a claim stands for its theorem.
        expected = {card for card, (doc, _, kind, _) in self.written.items() if doc or kind != 'theorem'}
        expected -= {ident(claim['theorem']) for claim in self.claims.values()}
        self.assertEqual(self.lean.keys(), expected)
        expected |= {f'{ROOT.name}-assumption-{key}' for key in self.config.get('boundaries', ())}
        counts = Counter(self.cards.ids)
        self.assertEqual((expected | self.rules.keys()) - counts.keys(), set())
        self.assertEqual({name for name, count in counts.items() if count > 1}, set())

    def test_links_lead_to_cards_and_files(self):
        local = {link[1:] for link in self.cards.links if link.startswith('#')}
        self.assertEqual(local - set(self.cards.ids), set())
        files = {link for link in self.cards.links if not link.startswith(('#', 'https://'))}
        self.assertEqual({link for link in files if not (ROOT.parent/link).is_file()}, set())
        for card, name, text in self.cards.named:
            if card in self.lean or card in self.rules:
                names = {name.split('.')[-1]}
                if card in self.claims:  # the card of a claim stands for its theorem too
                    names.add(self.claims[card]['theorem'].split('.')[-1])
                self.assertIn(text.split('.')[-1], names, card)
        if ETNA:
            pinned = f'{self.config["commit"]}/{check.SPEC}'
        else:
            pinned = '{revision}/{path}'.format(**self.config['sources'][0])
        repository = 'https://github.com/taikoxyz/taiko-mono/'
        self.assertEqual({link.split('#')[0] for link in self.cards.links if link.startswith(repository)},
                         {f'{repository}blob/{pinned}'})

    def test_code_links_each_name_to_the_card_that_lean_resolves_it_to(self):
        def card(name):  # a field, a constructor or a local function is on the card of its declaration
            while name and ident(name) not in self.written:
                name = name.rpartition('.')[0]
            return ident(name) if ident(name) in self.lean else ''

        expected = {name: set() for name in self.lean}
        for path in lean_files():
            text, index = path.read_text(), path.relative_to(ROOT).with_suffix('.ilean')
            lines = [0, *accumulate(len(line) + 1 for line in text.split('\n'))]
            for key, uses in json.loads((ROOT/'.lake/build/lib/lean'/index).read_text())['references'].items():
                name = json.loads(key).get('c', {}).get('n', '')
                for line, column, end_line, end_column, *owner in uses['usages']:
                    start, end = lines[line] + column, lines[end_line] + end_column
                    user = card(owner[0]) if owner else ''
                    # Lean also records names that the source does not write, and names in the proof of a theorem.
                    if (card(name) and user and text[start:end].split('.')[-1] == name.split('.')[-1]
                            and end <= text.index(self.lean[user]) + len(self.lean[user])):
                        expected[user].add(card(name))
        self.assertEqual({name: self.cards.uses[name] for name in self.lean}, expected)

    def test_lean_cards_show_the_docstring_and_code_of_their_declaration(self):
        for card, code in self.lean.items():
            doc, source, kind, _ = self.written[card]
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
                                 rf'{KINDS})\b))', card)
            _, *path, title = card.split('.')
            label = 'Headline claim' if card in self.claims else kind.capitalize() + '.'.join(path)
            self.assertEqual(plain(self.cards.text[card]), ''.join(map(plain, (
                title, label, doc, code, *(name + text for name, text in self.cards.rows[card])))), card)

    def test_card_rows_follow_from_the_configuration_and_the_links_in_code(self):
        cited, rests = {}, {}
        for rule, evidence in self.config.get('evidence', {}).items():
            for theorem in evidence['theorems']:
                cited.setdefault(ident(theorem), []).append(rule)
        for card in self.claims:
            seen, todo = set(), [card]
            while todo:
                new = self.cards.uses.get(todo.pop(), set()) - seen - {card}
                seen |= new
                todo += new
            rests[card] = seen

        def names(cards):
            return ' '.join(card.split('.')[-1] for card in cards)

        for card in self.lean:
            if card in self.claims:
                claim, proof = self.claims[card], ident(self.claims[card]['theorem'])
                expected = {'Proved by': proof.split('.', 1)[1],
                            'Rests on': f'{len(rests[card])} definitions {names(rests[card])}'}
                if ETNA:
                    expected['Assumptions'] = ' '.join(f'{key} {self.config["boundaries"][key]}'
                                                       for key in claim['assumptions'])
                    expected['Spec rules'] = ' '.join(cited[proof])
                else:
                    expected['Spec sections'] = ' '.join(section['heading'] for section in claim['sections'])
            elif self.written[card][2] == 'theorem':
                expected = {'Spec rules': ' '.join(cited[card])} if card in cited else {}
            else:
                users = [claim for claim in self.claims if card in rests[claim]]
                expected = {'Used by claims': names(users)} if users else {}
            self.assertEqual({name: words(text) for name, text in self.cards.rows[card]},
                             {name: words(text) for name, text in expected.items()}, card)

    @unittest.skipUnless(ETNA, 'only the Etna package has a specification')
    def test_rule_cards_show_the_specification_and_the_evidence(self):
        spec, written = check.pinned(self.config, check.SPEC), {}
        for line in spec.splitlines():
            _, *parts = check.INLINE_MARKER.split(line.replace(r'\|', '|'))  # `\|` is a pipe in a table
            written |= zip(parts[::2], parts[1::2])
        for block in re.findall(r'^ *```\w*\n(.*?)^ *```', spec, re.S | re.M):
            _, *parts = check.CODE_MARKER.split(block)
            written |= {rule: f'`{dedent(text.strip(chr(10)).split(chr(10) * 2)[0])}`'
                        for rule, text in zip(parts[::2], parts[1::2])}
        self.assertEqual(written.keys(), self.rules.keys())
        for rule, text in written.items():
            row, evidence = self.rules[rule], self.config['evidence'].get(rule)
            label = (STATUS[evidence['status'] if evidence else 'deferred'] if row['type'] == 'rule'
                     else row['type'].capitalize() + ', does not bind')
            proved = ('What is proved' + evidence['reason'] + 'Theorems'
                      + ''.join(name.split('.')[-1] for name in evidence['theorems'])) if evidence else ''
            self.assertEqual(plain(self.cards.text[rule]),
                             ''.join(map(plain, (rule, row['title'], label, text, proved))), rule)
            self.assertEqual(self.cards.spans[rule], re.findall('`([^`]+)`', row['title'] + text + proved), rule)
        for key, text in self.config['boundaries'].items():
            users = ''.join(claim['statement'].split('.')[-1] for claim in self.claims.values()
                            if key in claim['assumptions'])
            self.assertEqual(plain(self.cards.text[f'etna-assumption-{key}']),
                             plain(f'{key} Assumption {text} Used by claims {users}'), key)

    def test_introductions_limits_shared_variables_and_counts_are_complete(self):
        text = {card: plain(text) for card, text in self.cards.text.items()}
        for key, title in (('exclusions', 'Outside the claims'), ('drift', 'Differences from the specification text')):
            if key in self.config:
                self.assertEqual(text[f'{ROOT.name}-{key}'], plain(title + ''.join(self.config[key])), key)
        part = {card: 'claims' if card in self.claims else 'theorems' if self.written[card][2] == 'theorem' else 'model'
                for card in self.lean}
        introduction = next((block for block in (ROOT/'README.md').read_text().split('\n\n')
                             if block.startswith('**No end-to-end theorem')), '')
        for path in lean_files():
            source, file = path.read_text(), path.relative_to(ROOT)
            notes = re.search(r'/-!\s*(?:# [^\n]*)?(.*?)-/', source, re.S)
            shared = re.findall(r'^variable .*?(?=\n\S|\n\n)', source, re.S | re.M)
            if not ETNA and file.match('*Statements/Claims.lean'):
                introduction = notes[1]
            for kind in {part[card] for card in self.lean if self.written[card][3] == path}:
                expected = (f'{path.stem} {file.as_posix()}' + (notes[1] if notes and kind == 'model' else '')
                            + ('Shared by the declarations below: ' if shared else '') + '\n'.join(shared))
                group = f'{ROOT.name}-{kind}-{".".join(file.with_suffix("").parts)}'
                self.assertEqual(text.get(group), plain(expected), group)
        count = Counter(part.values())
        figures = (f'{count["claims"]} headline claims {count["theorems"] + count["claims"]} theorems '
                   f'{count["model"]} definitions')
        if ETNA:
            headings = {plain(re.sub(r'^#+ (?:Appendix )?([\w.]+?)[.:]? ', r'\1 ', line))
                        for line in check.pinned(self.config, check.SPEC).splitlines() if line.startswith('#')}
            sections = {}
            for rule, row in self.rules.items():
                self.assertIn(text[f'etna-spec-{row["section"]}'], headings)
                if row['type'] == 'rule':
                    status = self.config['evidence'].get(rule, {}).get('status', 'deferred')
                    sections.setdefault(row['section'], Counter())[status] += 1
            total = sum(sections.values(), Counter())
            key = ''.join(f'{label} {total[status]}' for status, label in STATUS.items())
            overview = ''.join(f'{text[f"etna-spec-{section}"]} {count.total() - count["deferred"]} of {count.total()}'
                               for section, count in sections.items())
            self.assertTrue(text['etna-rules'].endswith(plain(key + overview)))
            self.assertIn(plain(f'SPEC.md at {self.config["commit"][:9]} '), text['etna-rules'])
            figures += f'{total["partial"]} of {total.total()} spec rules partly proved'
        self.assertTrue(introduction)
        self.assertEqual(text[ROOT.name], plain(TITLES[ROOT.name] + introduction + figures))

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
