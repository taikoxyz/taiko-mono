#!/usr/bin/env python3
"""Write one package's part of STATEMENTS.html, the browsable form of the formal statements.

Run it from a package after `lake build`: `python3 ../scripts/statements_page.py .`. The page holds
one part per package. A run rewrites only the part of its package, so no run needs another package's
build. Names in the Lean code link to their declarations by the positions in the `.ilean` files. The
words come from docstrings, READMEs, manifests and the pinned specifications. `--check` compares the
committed page with a fresh rendering and writes nothing.
"""
import argparse
from bisect import bisect_right
from collections import Counter
from html import escape
import json
from pathlib import Path
import re
import sys

FORMAL = Path(__file__).resolve().parents[1]
PAGE = FORMAL/'STATEMENTS.html'
TEMPLATE = Path(__file__).with_name('statements_page.html')
# In page order: the title of each package and the prefix of its libraries.
PACKAGES = {'etna': ('Etna design', 'Etna'), 'derivation': ('Unzen derivation', 'Derivation'),
            'zk-gas': ('Unzen zk gas', 'ZkGas')}
PART = re.compile(r'<!-- package (\S+) -->\n(.*?)\n<!-- /package -->', re.S)
KINDS = r'theorem|def|abbrev|structure|inductive|class|instance'
KEYWORDS = (rf'\b(?:{KINDS}|where|deriving|fun|let|have|if|then|else|match|with|do|return|for|in|'
            r'Prop|Type|extends)\b|[∀∃λ]')
STATUS = {'partial': 'Partly proved', 'supporting': 'Supporting check', 'deferred': 'Not covered'}


def short(name):
    return re.sub(r'^(Etna\.Design|TaikoSpec(\.Derivation|\.ZkGas)?)\.', '', name)


def signature_end(text):
    """Offset of the `:=`, or of the first `|` of a proof by cases, that starts a theorem's proof."""
    depth = lets = 0
    for match in re.finditer(
            r'/-.*?-/|--[^\n]*|"(?:\\.|[^"\\])*"|[(\[{⟨]|[)\]}⟩]|\blet\b|:=|\n\s*\|(?=\s)', text, re.S):
        token = match[0]
        if token in '([{⟨':
            depth += 1
        elif token in ')]}⟩':
            depth -= 1
        elif depth == 0 and token == 'let':
            lets += 1
        elif depth == 0 and token == ':=' and lets:
            lets -= 1  # this `:=` belongs to a `let` of the statement
        elif depth == 0 and (token == ':=' or token.endswith('|')):
            return match.start()
    raise ValueError(f'no proof in {text[:80]!r}')


def lean_files(root):
    """The files of the libraries that the page shows, with their module names."""
    prefix = PACKAGES[root.name][1]
    for library in ('Model', 'Statements', 'Proofs'):
        for path in sorted((root/f'{prefix}{library}').rglob('*.lean')):
            yield '.'.join(path.relative_to(root).with_suffix('').parts), path


def load(root):
    """The introduction and variables of each module, and every public declaration.

    A declaration's `marks` are (start, end, target, field) offsets into its code: a use of
    `target`, or of the field or constructor `field` of `target`. A mark without a target is the
    declaration's own name, field or constructor.
    """
    modules, decls, indexes = {}, {}, {}
    for module, path in lean_files(root):
        text = path.read_text()
        index_path = root/'.lake/build/lib/lean'/(module.replace('.', '/') + '.ilean')
        index = json.loads(index_path.read_text())
        lines = [0]
        for line in text.split('\n'):
            lines.append(lines[-1] + len(line) + 1)
        intro = re.search(r'/-!(?:\s*# [^\n]*)?(.*?)-/', text, re.S)
        modules[module] = (intro[1].strip() if intro else '',
                           '\n'.join(re.findall(r'^variable .*', text, re.M)))
        indexes[module] = index['references'], lines
        for name, (l0, c0, l1, c1, n0, d0, n1, d1) in index['decls'].items():
            if name.startswith('_private.'):
                continue
            source = text[lines[l0] + c0:lines[l1] + c1]
            doc = re.match(r'/--(.*?)-/\s*', source, re.S)
            code = source[doc.end():] if doc else source
            kind = re.search(rf'\b({KINDS})\b', code)
            written = text[lines[n0] + d0:lines[n1] + d1]
            if not kind and name.rpartition('.')[0] in index['decls']:
                continue  # a local function, shown in the code of its definition
            if not kind or (kind[1] != 'instance' and written.split('.')[-1] != name.split('.')[-1]):
                raise ValueError(f'{index_path.name} does not match {path.name}; run `lake build`')
            if kind[1] == 'theorem':
                code = code[:signature_end(code)].rstrip()
            start = lines[l0] + c0 + (doc.end() if doc else 0)
            decls[name] = dict(module=module, kind=kind[1], doc=doc[1].strip() if doc else '',
                               code=code, start=start, marks=[])
    for module, (references, lines) in indexes.items():
        here = sorted((d['start'], name) for name, d in decls.items() if d['module'] == module)
        for key, uses in references.items():
            constant = json.loads(key).get('c', {}).get('n', '')
            target, field = constant, ''
            while target and target not in decls:
                target, _, last = target.rpartition('.')
                field = f'{last}.{field}' if field else last
            if not target:
                continue
            spots = [(use, target) for use in uses['usages']]
            if uses['definition']:
                spots.append((uses['definition'], ''))
            for (l0, c0, l1, c1, *_), link in spots:
                start, end = lines[l0] + c0, lines[l1] + c1
                at = bisect_right(here, (start, '\U0010ffff')) - 1
                owner = decls[here[at][1]] if at >= 0 else None
                if owner is None or end > owner['start'] + len(owner['code']):
                    continue
                start, end = start - owner['start'], end - owner['start']
                # Numerals, brackets and generated names are references without a written name.
                if owner['code'][start:end].split('.')[-1] == constant.split('.')[-1]:
                    owner['marks'].append((start, end, link, field))
    for decl in decls.values():
        decl['marks'] = sorted(set(decl['marks']))
        decl['uses'] = {m[2] for m in decl['marks'] if m[2]}
    return modules, decls


def closure(decls, name):
    """The declarations that `name` uses, through any number of steps, without `name`."""
    seen, todo = {name}, [name]
    while todo:
        new = decls[todo.pop()]['uses'] - seen
        seen |= new
        todo += new
    return seen - {name}


class Package:
    """One package's part of the page."""
    assumptions, rules, rule_pattern = {}, {}, '(?!)'
    limits_note = 'Where the claims stop, and where the model departs from the specification text on purpose.'

    def __init__(self, root):
        self.root, self.title = root, PACKAGES[root.name][0]
        self.modules, self.decls = load(root)
        self.config = json.loads((root/'spec-coverage.json').read_text())
        self.claims = self.config['claims']
        # A headline theorem is shown on the card of its statement.
        self.headlines = {claim['theorem']: claim['statement'] for claim in self.claims.values()}
        self.read_evidence()
        self.intro = self.introduction()
        statements = set(self.headlines.values())
        self.rests = {name: closure(self.decls, name) for name in statements}
        shown = statements | set(self.theorems) | {n for n, d in self.decls.items()
                                                   if d['module'].split('.')[0].endswith('Model')}
        for name in list(shown):
            shown |= closure(self.decls, name)
        self.decls = {name: d for name, d in sorted(
            self.decls.items(), key=lambda item: (item[1]['module'], item[1]['start'])) if name in shown}

    def read_evidence(self):
        # A theorem without a docstring is a proof step.
        self.theorems = {name: {} for name, d in self.decls.items()
                         if d['kind'] == 'theorem' and (d['doc'] or name in self.headlines)}
        self.theorems_note = ('Theorems behind the headline claims that have a description. Steps of a proof without '
                              'one are left out.')

    def introduction(self):
        return self.modules[f'{PACKAGES[self.root.name][1]}Statements.Claims'][0]

    def ident(self, name):
        return f'{self.root.name}.{short(name)}'

    def resolve(self, written, uses):
        """The one declaration that a code span in a docstring names, if it is clear."""
        found = [n for n in self.decls if n == written or n.endswith('.' + written)]
        plain = re.fullmatch(r'[a-z][A-Za-z0-9]*', written)
        return found[0] if len(found) == 1 and (not plain or found[0] in uses) else None

    def inline(self, text, own='', uses=(), lean=True):
        def render(match):
            code, bold, italic, label, url, escaped, rule = match.groups()
            if code is not None:
                target = self.resolve(code, uses) if lean else None
                body = f'<code>{escape(code)}</code>'
                return self.link(target, body) if target and target != own else body
            if bold is not None:
                return f'<b>{self.inline(bold, own, uses, lean)}</b>'
            if italic is not None:
                return f'<i>{self.inline(italic, own, uses, lean)}</i>'
            if label is not None:
                body = self.inline(label, own, uses, lean)
                return f'<a href="{escape(url)}">{body}</a>' if url.startswith('https://') else body
            if escaped is not None:
                return escape(escaped)
            return f'<a href="#{rule}">{rule}</a>' if rule in self.rules and rule != own else rule

        pattern = (r'`([^`]+)`|\*\*(.+?)\*\*|(?<![\w*])[_*](?=[^\s_*])([^_*]*)[_*](?![\w*])'
                   r'|\[((?:[^\[\]]|\\.)+)\]\(([^)]+)\)|\\([^\w\s])' rf'|\b({self.rule_pattern})\b')
        out, at = [], 0
        for match in re.finditer(pattern, text, re.S):
            out += [escape(text[at:match.start()]), render(match)]
            at = match.end()
        return ''.join(out) + escape(text[at:])

    def prose(self, text, **options):
        out = []
        for block in re.split(r'\n\s*\n', text.strip()):
            if block.startswith('```'):
                out.append(f'<pre><code>{escape(block.strip("`").strip())}</code></pre>')
                continue
            tag = 'ol' if re.search(r'^\s*1\. ', block, re.M) else 'ul'
            items = re.split(r'(?:^|\n)\s*' + (r'\d\. ' if tag == 'ol' else '- '), block)
            if items[0].strip():
                out.append(f'<p>{self.inline(items[0].strip(), **options)}</p>')
            if items[1:]:
                found = ''.join(f'<li>{self.inline(i.strip(), **options)}</li>' for i in items[1:])
                out.append(f'<{tag}>{found}</{tag}>')
        return ''.join(out)

    def link(self, name, body=None, field=''):
        data = f' data-f="{escape(field)}"' if field else ''
        card = self.headlines.get(name, name)
        return f'<a href="#{escape(self.ident(card))}"{data}>{body or escape(name.rsplit(".", 1)[-1])}</a>'

    def code(self, decl):
        """The declaration as written, with links, names in bold and marked keywords and comments."""
        text, marks = decl['code'], []
        for start, end, target, field in decl['marks']:
            body = escape(text[start:end])
            marks.append((start, end, self.link(target, body, field) if target
                          else f'<b data-f="{escape(field)}">{body}</b>'))
        for match in re.finditer(rf'(/-.*?-/|--[^\n]*)|{KEYWORDS}', text, re.S):
            tag = 'i' if match[1] else 's'
            marks.append((*match.span(), f'<{tag}>{escape(match[0])}</{tag}>'))
        out, at = [], 0
        # A comment comes before the marks inside it.
        for start, end, body in sorted(marks, key=lambda m: (m[0], -m[1])):
            if start >= at:
                out += [escape(text[at:start]), body]
                at = end
        return f'<pre><code>{"".join(out)}{escape(text[at:])}</code></pre>'

    def card(self, kind, ident, title, label, words, code='', facts=(), note=''):
        rows = ''.join(f'<dt>{name}</dt><dd>{body}</dd>' for name, body in facts if body)
        return (f'<article class="card {kind}" id="{escape(ident)}"><header><h5>{title}</h5>'
                f'<span class="kind">{label}</span>{note}</header><div class="row">'
                f'<div class="words">{words}</div>{code}</div>'
                + (f'<dl>{rows}</dl>' if rows else '') + '</article>')

    def evidence(self, theorem, claim=None):
        """The rows of a claim's or theorem's card that say what it assumes and what it reaches."""
        if not claim:
            return []
        path, revision = (self.config['sources'][0][key] for key in ('path', 'revision'))
        url = f'https://github.com/taikoxyz/taiko-mono/blob/{revision}/{path}'
        anchors = ((s['heading'], re.sub(r'[^\w -]', '', s['heading'].lower()).replace(' ', '-'))
                   for s in claim['sections'])
        links = ' · '.join(f'<a href="{url}#{anchor}">{self.inline(heading)}</a>' for heading, anchor in anchors)
        return [('Spec sections', f'<span>{links}</span>')]

    def claim_card(self, claim):
        name = claim['statement']
        decl, rests = self.decls[name], sorted(self.rests[name], key=list(self.decls).index)
        listed = f'<details class="rests"><summary>{len(rests)} definitions</summary>' + ' '.join(
            self.link(n) for n in rests) + '</details>'
        return self.card('claim', self.ident(name), escape(name.rsplit('.', 1)[-1]), 'Headline claim',
                         self.prose(decl['doc'], own=name, uses=decl['uses']), self.code(decl), [
                             ('Proved by', f'<code>{escape(short(claim["theorem"]))}</code>'),
                             *self.evidence(claim['theorem'], claim), ('Rests on', listed)])

    def decl_card(self, name):
        decl, title = self.decls[name], escape(name.rsplit('.', 1)[-1])
        words = self.prose(decl['doc'], own=name, uses=decl['uses'])
        path = f'<span class="path">{escape(short(name).rpartition(".")[0])}</span>'
        if name in self.theorems:
            return self.card('theorem', self.ident(name), title, 'Theorem', words, self.code(decl),
                             self.evidence(name), path)
        claims = ' '.join(self.link(c['statement']) for c in self.claims.values()
                          if name in self.rests[c['statement']])
        return self.card('definition', self.ident(name), title, decl['kind'].capitalize(), words,
                         self.code(decl), [('Used by claims', claims)], path)

    def part(self, ident, title, note, body):
        return (f'<section class="part" id="{self.root.name}-{ident}"><h3>{title}</h3><p class="note">{note}</p>'
                f'{body}</section>')

    def by_module(self, kind, cards):
        """The cards of `cards` (name, card) in one group per module."""
        groups = {}
        for name, card in cards:
            groups.setdefault(self.decls[name]['module'], []).append(card)
        out = []
        for module, found in groups.items():
            intro, variables = self.modules[module]
            title, path = module.split('.')[-1], module.replace('.', '/') + '.lean'
            out.append(f'<section class="group" id="{self.root.name}-{kind}-{module}"><header><h4>{title}</h4>'
                       f'<a class="path" href="{self.root.name}/{path}">{path}</a></header>'
                       + (f'<div class="intro">{self.prose(intro)}</div>' if kind == 'model' and intro else '')
                       + (f'<p class="intro">Shared by the declarations below: <code>{escape(variables)}</code></p>'
                          if variables else '') + ''.join(found) + '</section>')
        return ''.join(out)

    def limits(self):
        lists = [('Outside the claims', 'exclusions'), ('Differences from the specification text', 'drift')]
        return [self.part('limits', 'Limits', self.limits_note, ''.join(
            self.card('limit', f'{self.root.name}-{key}', f'<span>{title}</span>', '',
                      '<ul>' + ''.join(f'<li>{self.inline(i)}</li>' for i in self.config[key]) + '</ul>')
            for title, key in lists))]

    def figures(self, definitions):
        return [('claims', len(self.claims), 'headline claims'), ('theorems', len(self.theorems), 'theorems'),
                ('model', len(definitions), 'definitions')]

    def render(self):
        order = list(self.decls)
        claims = sorted(self.claims.values(), key=lambda c: order.index(c['statement']))
        definitions = [n for n in order if n not in self.theorems and n not in self.rests]
        others = [n for n in order if n in self.theorems and n not in self.headlines]
        figures = ''.join(f'<a href="#{self.root.name}-{part}"><b>{count}</b>{label}</a>'
                          for part, count, label in self.figures(definitions))
        return '\n'.join([
            f'<section class="package" id="{self.root.name}"><h2>{self.title}</h2>',
            f'<div class="note">{self.prose(self.intro)}</div><div class="figures">{figures}</div>',
            self.part('claims', 'Headline claims', 'What the package claims, in words and as the exact Lean statement.',
                      self.by_module('claims', [(c['statement'], self.claim_card(c)) for c in claims])),
            *self.limits(),
            self.part('model', 'Model', 'The definitions that the claims are about.',
                      self.by_module('model', [(n, self.decl_card(n)) for n in definitions])),
            self.part('theorems', 'Other theorems', self.theorems_note,
                      self.by_module('theorems', [(n, self.decl_card(n)) for n in others])),
            '</section>'])


class Etna(Package):
    """The Etna package also records the assumptions of each claim and the evidence for each spec rule."""

    def read_evidence(self):
        super().read_evidence()
        sys.path.insert(0, str(self.root/'scripts'))
        import check
        self.check, self.rules = check, check.rules(self.root)
        self.assumptions, self.rule_pattern = self.config['boundaries'], check.RULE_ID
        unknown = {name for row in self.rules.values() for name in row['theorems']} - set(self.theorems)
        if unknown:
            raise ValueError(f'spec-coverage.json cites no theorem with a description: {sorted(unknown)}')
        spec = check.pinned(self.config, check.SPEC)
        self.spec_url = f'https://github.com/taikoxyz/taiko-mono/blob/{self.config["commit"]}/{check.SPEC}'
        self.texts = self.rule_texts(spec)
        self.sections = dict(re.findall(r'^#+ (?:Appendix )?([0-9A-C.]+?)[.:]? (.+)$', spec, re.M))

    def introduction(self):
        limits = re.search(r'^\*\*No end-to-end theorem.*?(?=\n\n)', (self.root/'README.md').read_text(), re.S | re.M)
        if not limits:
            raise ValueError('README.md no longer has the paragraph on what the proofs do not show')
        return limits[0]

    def rule_texts(self, spec):
        """The text each rule ID covers, by the convention in rules/README.md: (is code, text)."""
        texts, lines = {}, spec.splitlines()
        for number, line in enumerate(lines):
            code = self.check.CODE_MARKER.match(line)
            if code:
                block = []
                for after in lines[number + 1:]:
                    if not after.strip() or after.startswith('```') or self.check.CODE_MARKER.match(after):
                        break
                    block.append(after)
                indent = min((len(b) - len(b.lstrip()) for b in block), default=0)
                texts[code[1]] = True, '\n'.join(b[indent:] for b in block)
            markers = list(self.check.INLINE_MARKER.finditer(line))
            for marker, after in zip(markers, markers[1:] + [None]):
                text = line[marker.end():after.start() if after else None].strip()
                if line.startswith('|'):  # a table row: `|` ends a cell and `\|` is a pipe in one
                    cells = (cell.strip().replace(r'\|', '|') for cell in re.split(r'(?<!\\)\|', text))
                    text = ' · '.join(filter(None, cells))
                texts[marker[1]] = False, text
        return texts

    def evidence(self, theorem, claim=None):
        assumed = ''.join(f'<details><summary><a href="#etna-assumption-{key}">{key}</a></summary>'
                          f'{self.prose(self.assumptions[key])}</details>'
                          for key in (claim['assumptions'] if claim else ()))
        rules = ' '.join(f'<a href="#{r}">{r}</a>' for r, row in self.rules.items() if theorem in row['theorems'])
        return [('Assumptions', assumed), ('Spec rules', rules)]

    def rule_card(self, rule):
        row, (is_code, text) = self.rules[rule], self.texts[rule]
        words = f'<pre><code>{escape(text)}</code></pre>' if is_code else f'<p>{self.inline(text, own=rule, lean=False)}</p>'
        status = row['status'] if row['type'] == 'rule' else 'unbinding'
        label = STATUS.get(status, f'{row["type"].capitalize()}, does not bind')
        theorems = ' '.join(map(self.link, row['theorems']))
        return self.card(f'rule {status}', rule, f'{rule} <span>{self.inline(row["title"], own=rule, lean=False)}</span>',
                         label, words, '', [('What is proved', self.inline(row['reason'])), ('Theorems', theorems)])

    def bar(self, rows):
        counts = Counter(row['status'] for row in rows if row['type'] == 'rule')
        total = sum(counts.values())
        bar = ''.join(f'<i class="{s}" style="width:{100*counts[s]/total:.1f}%"></i>' for s in STATUS if counts[s])
        return counts, total, f'<span class="bar">{bar}</span>'

    def figures(self, definitions):
        counts, total, _ = self.bar(self.rules.values())
        return [*super().figures(definitions), ('rules', f'{counts["partial"]} of {total}', 'spec rules partly proved')]

    def limits(self):
        assumptions = ''.join(self.card('assumption', f'etna-assumption-{key}', key, 'Assumption', self.prose(text), '', [
            ('Used by claims', ' '.join(self.link(c['statement']) for c in self.claims.values()
                                        if key in c['assumptions']))]) for key, text in self.assumptions.items())
        sections = {}
        for rule, row in self.rules.items():
            sections.setdefault(row['section'], []).append(rule)
        overview, groups = [], []
        for section, ids in sections.items():
            title = f'{section} {self.inline(self.sections[section], lean=False)}'
            counts, total, bar = self.bar([self.rules[r] for r in ids])
            if total:
                overview.append(f'<a href="#etna-spec-{section}"><span>{title}</span>{bar}'
                                f'<span>{total - counts["deferred"]} of {total}</span></a>')
            groups.append(f'<section class="group" id="etna-spec-{section}"><h4>{title}</h4>'
                          + ''.join(map(self.rule_card, ids)) + '</section>')
        counts, _, bar = self.bar(self.rules.values())
        key = ''.join(f'<span class="{status}">{label} {counts[status]}</span>' for status, label in STATUS.items())
        return [
            self.part('assumptions', 'Assumptions', 'What the headline claims take as given. A claim says nothing about '
                      'a system that breaks one of its assumptions.', assumptions),
            self.part('rules', 'Spec rules', f'Every rule of <a href="{self.spec_url}">SPEC.md at {self.config["commit"][:9]}</a> with the '
                      'theorems that reach it. A partly proved rule is proved only as far as its card says. A supporting '
                      'check is an exact guard or projection that does not count as a derived property. A rule marked as '
                      'not covered has no reviewed link to a theorem.',
                      f'{bar}<div class="key">{key}</div><div class="overview">{"".join(overview)}</div>'
                      + ''.join(groups))]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('package', type=Path, help='the package directory, built')
    parser.add_argument('--check', action='store_true', help='fail if the committed part is stale')
    args = parser.parse_args()
    try:
        root = args.package.resolve()
        part = (Etna if root.name == 'etna' else Package)(root).render()
        old = PAGE.read_text() if PAGE.exists() else ''
        parts = {**dict(PART.findall(old)), root.name: part}
        page = TEMPLATE.read_text().replace('{{packages}}', '\n'.join(
            f'<!-- package {name} -->\n{parts[name]}\n<!-- /package -->' for name in PACKAGES if name in parts))
        if not args.check:
            PAGE.write_text(page)
        elif page != old:
            raise ValueError(f'{PAGE.name} is stale; run `python3 ../scripts/statements_page.py .` in '
                             f'packages/formal/{root.name} and commit it')
    except (ValueError, KeyError, OSError) as error:
        print(f'statements page: {error}', file=sys.stderr)
        return 1
    print(f'{"Checked" if args.check else "Wrote"} the {root.name} part of {PAGE.name}, {len(part.encode()) // 1024} KiB')
    return 0


if __name__ == '__main__':
    sys.exit(main())
