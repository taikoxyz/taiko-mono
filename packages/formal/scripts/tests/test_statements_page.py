"""STATEMENTS.html shows every reviewed statement as written, in its place, and links names to the right cards.

Runs from a built package, like its gate, and checks the part of that package in the committed page, which `--check`
compares with the generator. The expected content comes from the Lean files, their `.ilean` indexes, the READMEs,
`spec-coverage.json` and the specification, and never from the generator.
"""
from collections import Counter
from html.parser import HTMLParser
from itertools import accumulate
import json
from pathlib import Path
import re
import sys
from textwrap import dedent
from types import SimpleNamespace
import unittest

ROOT = Path.cwd()
ETNA = ROOT.name == 'etna'
sys.path[:0] = [str(Path(__file__).resolve().parents[1]), str(ROOT/'scripts')]
import statements_page  # noqa: E402
if ETNA:
    import check  # noqa: E402

TITLES = {'etna': 'Etna design', 'derivation': 'Unzen derivation', 'zk-gas': 'Unzen zk gas'}
PARTS = {'claims': 'Headline claims', **({'assumptions': 'Assumptions', 'rules': 'Spec rules'} if ETNA else
                                         {'limits': 'Limits'}), 'model': 'Model', 'theorems': 'Other theorems'}
KINDS = 'theorem|def|abbrev|structure|inductive|class|instance'
STATUS = {'partial': 'Partly proved', 'supporting': 'Supporting check', 'deferred': 'Not covered'}
REPOSITORY = 'https://github.com/taikoxyz/taiko-mono/blob/'
MARKUP = re.compile(r'```\w*\n(.*?)\s*```|`([^`]+)`|\[((?:`[^`]*`|\\.|[^\[\]])+)\]\(([^)]+)\)|\\([^\w\s])'
                    r'|\*\*|(?<![\w*])[*_](?=[^\s*_])|(?<=[^\s*_])[*_](?![\w*])|(?:^|\n)\s*(?:-|\d\.) |\s+', re.S)


def ident(name):
    return f'{ROOT.name}.' + re.sub(r'^(Etna\.Design|TaikoSpec(\.Derivation|\.ZkGas)?)\.', '', name)


def plain(markdown):
    """What `Page` reads where the page shows `markdown`."""
    def shown(match):
        block, span, label, url, escaped = match.groups()
        if label:
            return plain(label) + (f'({url})' if url.startswith('https://') else '')
        return f'`{block or span}`' if block or span else escaped or ''
    return MARKUP.sub(shown, markdown)


def modules():
    """The path of each module that the page shows, by the name of the module."""
    paths = (path for library in ('Model', 'Statements', 'Proofs') for path in ROOT.glob(f'*{library}/**/*.lean'))
    return dict(sorted(('.'.join(path.relative_to(ROOT).with_suffix('').parts), path) for path in paths))


def declarations():
    """Every public declaration by card, with its docstring, its kind, its module and the source from its code on."""
    line = re.compile(r'^(?:(end\b)|(?:namespace|section|mutual)\b *(\S*)|(?:/--((?:(?!-/).)*)-/\s+)?'
                      rf'((?:@\[\w+\] )?({KINDS}) (\S+)))', re.S | re.M)
    found, scope = {}, []
    for module, path in modules().items():
        text = path.read_text()
        for match in line.finditer(text):
            end, opened, doc, code, kind, name = match.groups()
            if end:
                scope.pop()
            elif code:
                found[ident('.'.join([*filter(None, scope), name]))] = SimpleNamespace(
                    doc=doc or '', kind=kind, module=module, start=match.start(4), source=text[match.start(4):])
            else:
                scope.append(opened)
    return found


def empty(classes=''):
    return SimpleNamespace(classes=classes, text='', links=[], rows=[], code='', marks=[], bars=[])


class Page(HTMLParser):
    """The sections and articles of the page by id, and the ids of those inside each one.

    A block has its classes, its text, its links as (label, address), its rows with the same two parts, its code, the
    marks in the code as (offset, name, address, field), and what has the color of a status as (status, style). A text
    has code spans in backticks, the address after a link that leaves the page, and no other spaces.
    """

    def __init__(self, page):
        super().__init__()
        self.blocks, self.inside, self.open, self.tags = {'': empty()}, {'': []}, [''], []
        self.here, self.link, self.mark = self.blocks[''], None, None
        self.in_code = self.in_pre = False
        self.feed(page)
        self.close()
        assert not self.tags, self.tags

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'meta':
            return
        self.tags.append(tag)
        if tag in ('section', 'article'):
            block = attrs['id']
            assert block not in self.blocks, block
            self.inside[self.open[-1]].append(block)
            self.inside[block] = []
            self.open.append(block)
            self.here = self.blocks[block] = empty(attrs['class'])
            return
        if self.open[-1]:  # an id is an address, and other attributes could hide a part of a card
            assert attrs.keys() <= {'class', 'href', 'data-f', 'style'}, f'{tag} {attrs} in {self.open[-1]}'
        if attrs.get('class') in STATUS:
            self.here.bars.append((attrs['class'], attrs.get('style', '')))
        if tag == 'dt':
            self.here = empty()
            self.blocks[self.open[-1]].rows.append(self.here)
        elif tag == 'dd':
            self.here.text += ': '
        elif tag == 'code':
            self.here.text += '`'
            self.in_code = True
        elif tag == 'pre':
            self.here.code, self.here.marks, self.in_pre = '', [], True
        elif self.in_pre and tag in ('a', 'b'):
            self.mark = len(self.here.code), attrs.get('href', ''), attrs.get('data-f', '')
        elif tag == 'a':
            self.link = len(self.here.text), attrs['href']

    def handle_data(self, data):
        self.here.text += data if self.in_code else re.sub(r'\s', '', data)
        if self.in_pre:
            self.here.code += data

    def handle_endtag(self, tag):
        assert self.tags.pop() == tag, f'{tag} in {self.open[-1]}'
        if tag in ('section', 'article'):
            self.open.pop()
            self.here = self.blocks[self.open[-1]]
        elif tag == 'code':
            self.here.text += '`'
            self.in_code = False
        elif tag == 'pre':
            self.in_pre = False
        elif self.in_pre and tag in ('a', 'b'):
            start, address, field = self.mark
            self.here.marks.append((start, self.here.code[start:], address, field))
        elif tag == 'a':
            start, address = self.link
            if address.startswith('#'):
                self.here.links.append((self.here.text[start:], address))
            else:
                self.here.text += f'({address})'


class StatementsPageTests(unittest.TestCase):
    maxDiff = 4000

    @classmethod
    def setUpClass(cls):
        cls.page = Page(statements_page.PAGE.read_text())
        cls.config = json.loads((ROOT/'spec-coverage.json').read_text())
        cls.rules = check.rules(ROOT) if ETNA else {}
        cls.claims = {ident(claim['statement']): claim for claim in cls.config['claims'].values()}
        cls.written = declarations()
        # A theorem without a docstring is a step of a proof, and the card of a claim stands for its theorem.
        proofs = {ident(claim['theorem']): card for card, claim in cls.claims.items()}
        cls.part = {card: 'claims' if card in cls.claims else 'theorems' if d.kind == 'theorem' else 'model'
                    for card, d in cls.written.items() if (d.doc or d.kind != 'theorem') and card not in proofs}
        cls.card = {**{card: card for card in [*cls.part, *cls.rules]}, **proofs}
        cls.marks = cls.resolved()

    @classmethod
    def resolved(cls):
        """The marks that the code of each card must have, from the names that Lean resolved."""
        found = {card: [] for card in cls.part}
        for module, path in modules().items():
            text, index = path.read_text(), path.relative_to(ROOT).with_suffix('.ilean')
            lines = [0, *accumulate(len(line) + 1 for line in text.split('\n'))]
            shown = [(cls.written[card].start, len(cls.page.blocks[card].code), card) for card in cls.part
                     if cls.written[card].module == module and card in cls.page.blocks]
            for key, uses in json.loads((ROOT/'.lake/build/lib/lean'/index).read_text())['references'].items():
                name = json.loads(key).get('c', {}).get('n', '')
                owner = name  # of a field, a constructor or a local function, the declaration that has it
                while owner and ident(owner) not in cls.written:
                    owner = owner.rpartition('.')[0]
                if not owner or ident(owner) not in cls.card:
                    continue
                for place, address in [*((use, f'#{cls.card[ident(owner)]}') for use in uses['usages']),
                                    *([(uses['definition'], '')] if uses['definition'] else [])]:
                    start, end = lines[place[0]] + place[1], lines[place[2]] + place[3]
                    if text[start:end].split('.')[-1] != name.split('.')[-1]:
                        continue  # Lean also records names that the source does not write
                    for first, length, user in shown:
                        if first <= start and end <= first + length:
                            found[user].append((start - first, text[start:end], address, name[len(owner) + 1:]))
        return {card: sorted(set(marks)) for card, marks in found.items()}

    def links(self, markdown, own='', uses=()):
        """The links in `markdown`: each rule, and each code span that names one card, if it can be no other word."""
        found = []
        for span, rule in re.findall(rf'`([^`]+)`|\b({check.RULE_ID if ETNA else "(?!)"})\b', markdown):
            named = [name for name in self.card if name.endswith(f'.{span}')] if span else [rule]
            if (len(named) == 1 and named[0] not in ('', own) and named[0] in self.card
                    and (not re.fullmatch('[a-z][A-Za-z0-9]*', span) or self.card[named[0]] in uses)):
                found.append((f'`{span}`' if span else rule, f'#{self.card[named[0]]}'))
        return found

    def row(self, title, text='', links=(), names=()):
        """A row that shows `text` with `links`, and then a link for each of `names`."""
        links = [*links, *((name if name in self.rules else name.split('.')[-1], f'#{self.card[name]}')
                           for name in names)]
        return f'{plain(title)}: {plain(text)}{"".join(label for label, _ in links[len(links) - len(names):])}', links

    def assert_block(self, block, classes, text, links=(), rows=(), bars=()):
        found = self.page.blocks[block]
        self.assertEqual((found.classes, found.text, found.links), (classes, text, list(links)), block)
        self.assertEqual(found.bars, list(bars), block)
        self.assertEqual([(row.text, row.links) for row in found.rows], list(rows), block)

    def test_every_claim_definition_theorem_assumption_and_rule_has_its_place(self):
        expected = {ROOT.name: [f'{ROOT.name}-{part}' for part in PARTS]}
        if ETNA:
            expected['etna-assumptions'] = [f'etna-assumption-{key}' for key in self.config['boundaries']]
        else:
            expected[f'{ROOT.name}-limits'] = [f'{ROOT.name}-exclusions', f'{ROOT.name}-drift']
        groups = [(f'{ROOT.name}-{part}', f'{ROOT.name}-{part}-{self.written[card].module}', card)
                  for card, part in self.part.items()]
        for part, group, card in groups + [('etna-rules', f'etna-spec-{row["section"]}', rule)
                                           for rule, row in self.rules.items()]:
            if group not in expected:
                expected.setdefault(part, []).append(group)
            expected.setdefault(group, []).append(card)
        found, todo = {}, [ROOT.name]
        while todo:
            block = todo.pop()
            if self.page.inside[block]:
                found[block] = self.page.inside[block]
                todo += found[block]
        self.assertEqual(found, expected)
        self.assertEqual(self.page.inside[''], list(TITLES))
        for part, title in PARTS.items():
            found = self.page.blocks[f'{ROOT.name}-{part}']
            self.assertEqual((found.classes, found.text[:len(plain(title))]), ('part', plain(title)))

    def test_lean_cards_show_the_docstring_and_code_of_their_declaration(self):
        for card, part in self.part.items():
            declared, code = self.written[card], self.page.blocks[card].code
            self.assertTrue(declared.source.startswith(code), card)
            rest = declared.source[len(code):]
            if part == 'theorems':  # the proof starts after it, and outside brackets it has one `:=` for each `let`
                self.assertRegex(rest, r'\A(?:\s*:=|\n\s*\|)', card)
                outer, inner = code, None
                while outer != inner:
                    inner, outer = outer, re.sub(r'[(\[{⟨][^()\[\]{}⟨⟩]*[)\]}⟩]', '', outer)
                self.assertNotRegex(outer, r'[()\[\]{}⟨⟩]', card)
                self.assertEqual(outer.count(':='), len(re.findall(r'\blet\b', outer)), card)
            else:  # it ends where the next command starts
                self.assertRegex(rest, r'\A\s*(?:\Z|\n(?:/-|@\[|(?:private|end|namespace|section|mutual|'
                                 rf'{KINDS})\b))', card)
            self.assertEqual(self.page.blocks[card].marks, self.marks[card], card)

    def test_lean_cards_say_what_a_claim_rests_on_and_where_a_name_is_used(self):
        uses = {card: {address[1:] for *_, address, _ in marks if address} for card, marks in self.marks.items()}
        cited, rests, order = {}, {}, list(self.written)
        for rule in self.rules:
            for theorem in self.config['evidence'].get(rule, {'theorems': ()})['theorems']:
                cited.setdefault(ident(theorem), []).append(rule)
        for card in self.claims:
            seen, todo = set(), [card]
            while todo:
                new = uses[todo.pop()] - seen - {card}
                seen |= new
                todo += new
            rests[card] = sorted(seen, key=order.index)
        for card, part in self.part.items():
            declared, (_, *path, title) = self.written[card], card.split('.')
            if part == 'claims':
                claim, proof = self.claims[card], ident(self.claims[card]['theorem'])
                rows = [self.row('Proved by', f'`{proof.split(".", 1)[1]}`')]
                if ETNA:
                    texts = [(key, self.config['boundaries'][key]) for key in claim['assumptions']]
                    rows.append(self.row('Assumptions', '\n'.join(f'{key}\n\n{text}\n' for key, text in texts), [
                        link for key, text in texts for link in ((key, f'#etna-assumption-{key}'), *self.links(text))]))
                    rows.append(self.row('Spec rules', names=cited[proof]))
                else:
                    source = '{revision}/{path}'.format(**self.config['sources'][0])
                    anchors = [re.sub(r'[^\w-]', '', section['heading'].lower().replace(' ', '-'))
                               for section in claim['sections']]
                    rows.append((plain('Spec sections: ') + ' ' + '·'.join(
                        f'{plain(section["heading"])}({REPOSITORY}{source}#{anchor})'
                        for section, anchor in zip(claim['sections'], anchors)), []))
                rows.append(self.row('Rests on', f'{len(rests[card])} definitions', names=rests[card]))
                kind, label = 'claim', 'Headline claim'
            else:
                kind, label = 'definition', declared.kind.capitalize() + '.'.join(path)
                if part == 'theorems':
                    kind = 'theorem'
                    rows = [self.row('Spec rules', names=cited[card])] if card in cited else []
                else:
                    users = [claim for claim in self.claims if card in rests[claim]]
                    rows = [self.row('Used by claims', names=users)] if users else []
            self.assert_block(card, f'card {kind}',
                              f'{title}{plain(label)}{plain(declared.doc)}`{self.page.blocks[card].code}`',
                              self.links(declared.doc, card, uses[card]), rows)

    @unittest.skipUnless(ETNA, 'only the Etna package has a specification')
    def test_rule_cards_show_the_specification_and_the_evidence(self):
        spec, written = check.pinned(self.config, check.SPEC), {}
        for line in spec.splitlines():
            _, *parts = check.INLINE_MARKER.split(line)
            for rule, text in zip(parts[::2], parts[1::2]):
                if line.startswith('|'):  # a row of a table, where `\|` is a pipe in a cell
                    cells = [cell.strip() for cell in re.split(r'(?<!\\)\|', text)]
                    text = ' · '.join(filter(None, cells)).replace(r'\|', '|')
                written[rule] = text
        for block in re.findall(r'^ *```\w*\n(.*?)^ *```', spec, re.S | re.M):
            _, *parts = check.CODE_MARKER.split(block)
            written |= {rule: f'`{dedent(text.strip(chr(10)).split(chr(10) * 2)[0])}`'
                        for rule, text in zip(parts[::2], parts[1::2])}
        self.assertEqual(written.keys(), self.rules.keys())
        for rule, text in written.items():
            row, evidence = self.rules[rule], self.config['evidence'].get(rule)
            status = evidence['status'] if evidence else 'deferred' if row['type'] == 'rule' else 'unbinding'
            label = STATUS.get(status, row['type'].capitalize() + ', does not bind')
            rows = evidence and [
                self.row('What is proved', evidence['reason'], self.links(evidence['reason'])),
                self.row('Theorems', names=[ident(theorem) for theorem in evidence['theorems']])]
            mentioned = [link for link in self.links(row['title'] + ' ' + text, rule) if link[1][1:] in self.rules]
            self.assert_block(rule, f'card rule {status}', rule + plain(row['title']) + plain(label) + plain(text),
                              mentioned, rows or ())

    def test_assumptions_limits_introductions_and_counts_are_complete(self):
        for key, text in self.config.get('boundaries', {}).items():
            users = [card for card, claim in self.claims.items() if key in claim['assumptions']]
            self.assert_block(f'etna-assumption-{key}', 'card assumption', f'{key}Assumption{plain(text)}',
                              self.links(text), [self.row('Used by claims', names=users)] if users else [])
        for key, title in (('exclusions', 'Outside the claims'), ('drift', 'Differences from the specification text')):
            if key in self.config:
                text = '\n'.join(self.config[key])
                self.assert_block(f'{ROOT.name}-{key}', 'card limit', plain(title) + plain(text), self.links(text))
        introduction = next((block for block in (ROOT/'README.md').read_text().split('\n\n')
                             if block.startswith('**No end-to-end theorem')), '')
        for module, path in modules().items():
            source, file = path.read_text(), f'{module.replace(".", "/")}.lean'
            notes = re.search(r'/-!\s*(?:# [^\n]*)?(.*?)-/', source, re.S)
            shared = re.findall(r'^variable .*?(?=\n\S|\n\n)', source, re.S | re.M)
            if not ETNA and module.endswith('Statements.Claims'):
                introduction = notes[1]
            for part in {part for card, part in self.part.items() if self.written[card].module == module}:
                text = notes[1] if notes and part == 'model' else ''
                variables = f'Shared by the declarations below: `{chr(10).join(shared)}`' if shared else ''
                self.assert_block(f'{ROOT.name}-{part}-{module}', 'group',
                                  f'{path.stem}{file}({ROOT.name}/{file}){plain(text)}{plain(variables)}',
                                  self.links(text))
        count = Counter(self.part.values())
        figures = [(f'{count["claims"]} headline claims', 'claims'),
                   (f'{count["theorems"] + count["claims"]} theorems', 'theorems'),
                   (f'{count["model"]} definitions', 'model')]
        if ETNA:
            headings = dict(re.findall(r'^#+ (?:Appendix )?([0-9A-C.]*[0-9A-C])[.:]? (.+)$',
                                       check.pinned(self.config, check.SPEC), re.M))
            sections, bars = {}, []
            for rule, row in self.rules.items():
                name = f'{row["section"]} {headings[row["section"]]}'
                self.assert_block(f'etna-spec-{row["section"]}', 'group', plain(name))
                if row['type'] == 'rule':
                    status = self.config['evidence'].get(rule, {}).get('status', 'deferred')
                    sections.setdefault((row['section'], name), Counter())[status] += 1
            total = sum(sections.values(), Counter())
            overview = [(plain(f'{name} {count.total() - count["deferred"]} of {count.total()}'),
                         f'#etna-spec-{section}') for (section, name), count in sections.items()]
            key = ''.join(f'{label} {total[status]}' for status, label in STATUS.items())
            found = self.page.blocks['etna-rules']
            self.assertEqual(found.links, overview)
            for count in (total, *sections.values()):
                bars += [(status, f'width:{100 * count[status] / count.total():.1f}%')
                         for status in STATUS if count[status]]
                bars += [(status, '') for status in STATUS] if count is total else []  # the key, after the first bar
            self.assertEqual(found.bars, bars)
            self.assertTrue(found.text.endswith(plain(key) + ''.join(label for label, _ in overview)))
            commit = self.config['commit']
            self.assertIn(plain(f'SPEC.md at {commit[:9]}') + f'({REPOSITORY}{commit}/{check.SPEC})', found.text)
            figures.append((f'{total["partial"]} of {total.total()} spec rules partly proved', 'rules'))
        self.assertTrue(introduction)
        figures = [(plain(label), f'#{ROOT.name}-{part}') for label, part in figures]
        text = plain(TITLES[ROOT.name] + '\n' + introduction) + ''.join(label for label, _ in figures)
        self.assert_block(ROOT.name, 'package', text, self.links(introduction) + figures)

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
