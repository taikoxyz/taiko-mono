#!/usr/bin/env python3
"""Write STATEMENTS.html, the browsable form of the headline statements and the rule evidence.

Run it after `lake build`: names in the Lean code link to their declarations by the positions in
the `.ilean` files. Every word on the page comes from a docstring, the README, the pinned SPEC.md
or a manifest. `--check` compares the committed page with a fresh rendering and writes nothing.
"""
import argparse
from bisect import bisect_right
from collections import Counter
from html import escape
import json
from pathlib import Path
import re
import sys

from audit_proofs import GRAPH, ROOT
import rule_coverage

PAGE = 'STATEMENTS.html'
TEMPLATE = Path(__file__).with_name('statements_page.html')
LIBRARIES = ('EtnaModel', 'EtnaStatements', 'EtnaProofs')
KINDS = r'theorem|def|abbrev|structure|inductive|class|instance'
KEYWORDS = (rf'\b(?:{KINDS}|where|deriving|fun|let|have|if|then|else|match|with|do|return|for|in|'
            r'Prop|Type|extends)\b|[∀∃λ]')
STATUS = {'partial': 'Partly proved', 'supporting': 'Supporting check', 'deferred': 'Not covered'}


def short(name):
    return name.removeprefix('Etna.Design.')


def signature_end(text):
    """Offset of the `:=` that starts a theorem's proof."""
    depth = 0
    for match in re.finditer(r'/-.*?-/|--[^\n]*|"(?:\\.|[^"\\])*"|[(\[{⟨]|[)\]}⟩]|:=', text, re.S):
        token = match[0]
        if token in '([{⟨':
            depth += 1
        elif token in ')]}⟩':
            depth -= 1
        elif token == ':=' and depth == 0:
            return match.start()
    raise ValueError(f'no proof in {text[:80]!r}')


def load(root=ROOT):
    """Module introductions and every public declaration, in source order.

    A declaration's `marks` are (start, end, target, field) offsets into its code: a use of
    `target`, or of the field or constructor `field` of `target`. A mark without a target is the
    declaration's own name, field or constructor.
    """
    modules, decls, indexes = {}, {}, {}
    for library in LIBRARIES:
        for path in GRAPH.library_files(root, library):
            module, text = GRAPH.module_name(root, path), path.read_text()
            index_path = root/'.lake/build/lib/lean'/(module.replace('.', '/') + '.ilean')
            index = json.loads(index_path.read_text())
            lines = [0]
            for line in text.split('\n'):
                lines.append(lines[-1] + len(line) + 1)
            intro = re.search(r'/-!(.*?)-/', text, re.S)
            modules[module] = intro[1].strip() if intro else ''
            indexes[module] = index['references'], lines
            for name, (l0, c0, l1, c1, n0, d0, n1, d1) in index['decls'].items():
                if name.startswith('_private.'):
                    continue
                source = text[lines[l0] + c0:lines[l1] + c1]
                doc = re.match(r'/--(.*?)-/\s*', source, re.S)
                code = source[doc.end():] if doc else source
                kind = re.search(rf'\b({KINDS})\b', code)
                written = text[lines[n0] + d0:lines[n1] + d1]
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


def rule_texts(spec):
    """The text each rule ID covers, by the convention in rules/README.md: (is code, text)."""
    texts, lines = {}, spec.splitlines()
    for number, line in enumerate(lines):
        code = rule_coverage.CODE_MARKER.match(line)
        if code:
            block = []
            for after in lines[number + 1:]:
                if not after.strip() or after.startswith('```') or rule_coverage.CODE_MARKER.match(after):
                    break
                block.append(after)
            indent = min((len(b) - len(b.lstrip()) for b in block), default=0)
            texts[code[1]] = True, '\n'.join(b[indent:] for b in block)
        markers = list(rule_coverage.INLINE_MARKER.finditer(line))
        for marker, after in zip(markers, markers[1:] + [None]):
            text = line[marker.end():after.start() if after else None].strip()
            texts[marker[1]] = False, ' · '.join(filter(None, map(str.strip, re.split(r'(?<!\\)\|', text))))
    return texts


class Page:
    def __init__(self, root=ROOT, repo=rule_coverage.REPO):
        self.modules, self.decls = load(root)
        config = rule_coverage.coverage.load_config(root)
        self.commit, self.claims, self.assumptions = (config[k] for k in ('commit', 'claims', 'boundaries'))
        self.theorems = {t['declaration']: t for t in
                         json.loads((root/'manifests/design.json').read_text())['theorems']}
        rows = rule_coverage.rule_rows(root, repo)
        self.rules = {row['rule']: row for row in rows if row['type'] != 'retired'}
        spec = rule_coverage.coverage.pinned_text(config, rule_coverage.SPEC_PATH, repo)
        self.texts = rule_texts(spec)
        self.sections = dict(re.findall(r'^#+ (?:Appendix )?([0-9A-C.]+?)[.:]? (.+)$', spec, re.M))
        limits = re.search(r'^\*\*No end-to-end theorem.*?(?=\n\n)', (root/'README.md').read_text(), re.S | re.M)
        if not limits:
            raise ValueError('README.md no longer has the paragraph on what the proofs do not show')
        self.limits = limits[0]
        # A headline theorem is shown on the card of its statement.
        self.headlines = {claim['theorem']: claim['statement'] for claim in self.claims.values()}
        statements = set(self.headlines.values())
        self.rests = {name: closure(self.decls, name) for name in statements}
        shown = statements | set(self.theorems) | {n for n, d in self.decls.items()
                                                   if d['module'].startswith('EtnaModel')}
        for name in list(shown):
            shown |= closure(self.decls, name)
        self.decls = {name: d for name, d in sorted(
            self.decls.items(), key=lambda item: (item[1]['module'], item[1]['start'])) if name in shown}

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

        pattern = (r'`([^`]+)`|\*\*(.+?)\*\*|(?<!\w)_([^_\s][^_]*)_(?!\w)|\[((?:[^\[\]]|\\.)+)\]\(([^)]+)\)'
                   rf'|\\([^\w\s])|\b({rule_coverage.RULE_ID})\b')
        out, at = [], 0
        for match in re.finditer(pattern, text, re.S):
            out += [escape(text[at:match.start()]), render(match)]
            at = match.end()
        return ''.join(out) + escape(text[at:])

    def prose(self, text, **options):
        out = []
        for block in re.split(r'\n\s*\n', text.strip()):
            items = re.split(r'(?:^|\n)\s*- ', block)
            if items[0].strip():
                out.append(f'<p>{self.inline(items[0].strip(), **options)}</p>')
            if items[1:]:
                out.append('<ul>' + ''.join(f'<li>{self.inline(i.strip(), **options)}</li>' for i in items[1:]) + '</ul>')
        return ''.join(out)

    def link(self, name, body=None, field=''):
        data = f' data-f="{escape(field)}"' if field else ''
        card = self.headlines.get(name, name)
        return f'<a href="#{escape(short(card))}"{data}>{body or escape(name.rsplit(".", 1)[-1])}</a>'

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
        return (f'<article class="card {kind}" id="{escape(ident)}"><header><h4>{title}</h4>'
                f'<span class="kind">{label}</span>{note}</header><div class="row">'
                f'<div class="words">{words}</div>{code}</div>'
                + (f'<dl>{rows}</dl>' if rows else '') + '</article>')

    def rule_links(self, theorem):
        return ' '.join(f'<a href="#{r}">{r}</a>' for r, row in self.rules.items() if theorem in row['theorems'])

    def claim_card(self, claim):
        name, theorem = claim['statement'], self.theorems[claim['theorem']]
        decl, rests = self.decls[name], sorted(self.rests[name], key=list(self.decls).index)
        listed = f'<details class="rests"><summary>{len(rests)} definitions</summary>' + ' '.join(
            self.link(n) for n in rests) + '</details>'
        assumed = ''.join(f'<details><summary><a href="#assumption-{key}">{key}</a></summary>'
                          f'{self.prose(self.assumptions[key])}</details>' for key in claim['assumptions'])
        return self.card('claim', short(name), escape(name.rsplit('.', 1)[-1]), 'Headline claim',
                         self.prose(decl['doc'], own=name, uses=decl['uses']), self.code(decl), [
                             ('Proved by', f'<code>{escape(short(claim["theorem"]))}</code>'),
                             ('Scope', self.inline(theorem['scope'])), ('Assumptions', assumed),
                             ('Spec rules', self.rule_links(claim['theorem'])), ('Rests on', listed)])

    def decl_card(self, name):
        decl, title = self.decls[name], escape(name.rsplit('.', 1)[-1])
        words = self.prose(decl['doc'], own=name, uses=decl['uses'])
        path = f'<span class="path">{escape(short(name).rsplit(".", 1)[0])}</span>'
        if name in self.theorems:
            theorem = self.theorems[name]
            return self.card('theorem', short(name), title, 'Theorem', words, self.code(decl), [
                ('Scope', self.inline(theorem['scope'])),
                ('Assumptions', ' '.join(map(self.inline, theorem['assumptions']))),
                ('Spec rules', self.rule_links(name))], path)
        claims = ' '.join(self.link(c['statement']) for c in self.claims.values()
                          if name in self.rests[c['statement']])
        return self.card('definition', short(name), title, decl['kind'].capitalize(), words,
                         self.code(decl), [('Used by claims', claims)], path)

    def rule_card(self, rule):
        row, (is_code, text) = self.rules[rule], self.texts[rule]
        words = f'<pre><code>{escape(text)}</code></pre>' if is_code else f'<p>{self.inline(text, own=rule, lean=False)}</p>'
        status = row['status'] if row['type'] == 'rule' else 'unbinding'
        label = STATUS.get(status, f'{row["type"].capitalize()}, does not bind')
        theorems = ' '.join(map(self.link, row['theorems']))
        return self.card(f'rule {status}', rule, f'{rule} <span>{self.inline(row["title"], own=rule, lean=False)}</span>',
                         label, words, '', [('What is proved', self.inline(row['reason'])), ('Theorems', theorems)])

    def coverage(self, rows):
        counts = Counter(row['status'] for row in rows if row['type'] == 'rule')
        total = sum(counts.values())
        bar = ''.join(f'<i class="{s}" style="width:{100*counts[s]/total:.1f}%"></i>' for s in STATUS if counts[s])
        return counts, total, f'<span class="bar">{bar}</span>'

    def render(self):
        def by_module(names, kind):
            groups = {}
            for name in names:
                groups.setdefault(self.decls[name]['module'], []).append(name)
            return ''.join(f'<section class="group" id="{kind}-{m.split(".")[-1]}"><h3>{m.split(".")[-1]}</h3>'
                           + (f'<div class="intro">{self.prose(self.modules[m])}</div>' if kind == 'model' else '')
                           + ''.join(map(self.decl_card, names)) + '</section>' for m, names in groups.items())

        claims = {}
        for claim in sorted(self.claims.values(), key=lambda c: list(self.decls).index(c['statement'])):
            claims.setdefault(self.decls[claim['statement']]['module'].split('.')[-1], []).append(claim)
        definitions = [n for n in self.decls if n not in self.theorems and n not in self.rests]
        sections = {}
        for rule, row in self.rules.items():
            sections.setdefault(row['section'], []).append(rule)
        overview, rules = [], []
        for section, ids in sections.items():
            title = f'{section} {self.inline(self.sections[section], lean=False)}'
            counts, total, bar = self.coverage([self.rules[r] for r in ids])
            if total:
                overview.append(f'<a href="#spec-{section}"><span>{title}</span>{bar}'
                                f'<span>{total - counts["deferred"]} of {total}</span></a>')
            rules.append(f'<section class="group" id="spec-{section}"><h3>{title}</h3>'
                         + ''.join(map(self.rule_card, ids)) + '</section>')
        counts, total, bar = self.coverage(self.rules.values())
        values = dict(
            commit=self.commit, short_commit=self.commit[:9], limits=self.prose(self.limits),
            claim_count=len(self.claims), theorem_count=len(self.theorems),
            definition_count=len(definitions), rule_count=total, bar=bar, **counts,
            claims=''.join(f'<section class="group" id="claims-{m}"><h3>{m}</h3>{"".join(map(self.claim_card, c))}</section>'
                           for m, c in claims.items()),
            assumptions=''.join(self.card('assumption', f'assumption-{key}', key, 'Assumption', self.prose(text), '', [
                ('Used by claims', ' '.join(self.link(c['statement']) for c in self.claims.values()
                                            if key in c['assumptions']))]) for key, text in self.assumptions.items()),
            overview=''.join(overview), rules=''.join(rules), model=by_module(definitions, 'model'),
            theorems=by_module([n for n in self.decls if n in self.theorems and n not in self.headlines], 'theorems'))
        return re.sub(r'\{\{(\w+)\}\}', lambda m: str(values[m[1]]), TEMPLATE.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--check', action='store_true', help='fail if the committed page is stale')
    args = parser.parse_args()
    try:
        page = Page().render()
        if not args.check:
            (ROOT/PAGE).write_text(page)
        elif (ROOT/PAGE).read_text() != page:
            raise ValueError(f'{PAGE} is stale; run `python3 scripts/statements_page.py` and commit it')
    except (ValueError, KeyError, OSError) as error:
        print(f'statements page: {error}', file=sys.stderr)
        return 1
    print(f'{"Checked" if args.check else "Wrote"} {PAGE}, {len(page.encode()) // 1024} KiB')
    return 0


if __name__ == '__main__':
    sys.exit(main())
