#!/usr/bin/env python3
"""Checks that need no Lean: sources, imports, build settings and the evidence for the specification.

CI runs this before `lake build`, so no package code runs first. `rules` also gives
../scripts/statements_page.py the reviewed evidence for each rule of the specification.
"""
import hashlib
import json
from pathlib import Path
import re
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[2]
# Each library and the libraries that it may import, besides Init, Std and JSON_IMPORT.
LIBRARIES = {
    'EtnaModel': {'EtnaModel'},
    'EtnaStatements': {'EtnaStatements', 'EtnaModel'},
    'EtnaProofs': {'EtnaProofs', 'EtnaStatements', 'EtnaModel'},
    'EtnaWitnesses': {'EtnaWitnesses', 'EtnaProofs', 'EtnaStatements', 'EtnaModel'},
    'EtnaVectors': {'EtnaVectors', 'EtnaModel'},
}
LAKEFILE = {
    'name': 'etna', 'version': '0.2.0', 'defaultTargets': ['EtnaModel', 'EtnaStatements', 'EtnaProofs', 'EtnaVectors'],
    'lean_lib': [{'name': name} for name in LIBRARIES],
    'lean_exe': [{'name': 'etna-vectors', 'root': 'EtnaVectors.Main'}],
}
TOOLCHAIN = 'leanprover/lean4:v4.35.0'

TOKEN = re.compile(r'''--[^\n]*|/-|"(?:\\.|[^"\\])*"|'(?:\\[^']+|[^'\\\n])'|[^\W\d][\w'.!?]*|\S''', re.S)
# Words that run code while Lean elaborates, change what the source reads as, or skip a proof.
FORBIDDEN = set('''
    sorry admit native_decide axiom unsafe partial opaque implemented_by extern csimp
    run_cmd run_elab run_meta run_tac by_elab elab elab_rules macro macro_rules syntax simproc
    declare_syntax_cat notation infix infixl infixr prefix postfix binder_predicate
    initialize builtin_initialize register_option attribute
'''.split())
WITNESS_OPTIONS = {'maxRecDepth', 'exponentiation.threshold'}
# Lean's JSON reader, which EtnaVectors alone may use: it reads testdata/etna_vectors/vectors.json.
JSON_IMPORT = 'Lean.Data.Json'
JSON_WORDS = {JSON_IMPORT, 'Lean.Json', 'Lean.Json.parse'}

SPEC = 'packages/protocol/docs/etna/SPEC.md'
INDEX = 'packages/protocol/docs/etna/rules/INDEX.md'
RULE_ID = r'[A-Z]+-[0-9A-C.]+-[0-9]+[a-z]?'
CODE_MARKER = re.compile(rf'^[ \t]*//[ \t]*\[({RULE_ID})\][ \t]*$', re.M)
INLINE_MARKER = re.compile(rf'\*\*\[({RULE_ID})\]\*\*')
INDEX_ROW = re.compile(rf'^\| ({RULE_ID}) +\| (rule|limitation|assumption|retired) +\| (.+?) +\| ([0-9A-C.]+) +\|', re.M)
# LAND-6.1-10 makes the checks in this block normative, so they are part of its text.
LAND_CHECKS = re.compile(r"<summary>Reference Solidity: land's checks.*?</details>", re.S)
STATEMENTS = 'Etna.Design.Statements.'


def tokens(text):
    """The words and symbols of a Lean source, without comments and the contents of strings."""
    out, at = [], 0
    while match := TOKEN.search(text, at):
        token, at = match[0], match.end()
        if token == '/-':
            depth = 1
            while depth:
                edge = re.compile(r'/-|-/').search(text, at)
                if not edge:
                    raise ValueError('unterminated comment')
                depth += 1 if edge[0] == '/-' else -1
                at = edge.end()
        elif token in ('"', '«'):
            raise ValueError(f'unsupported {token}')
        elif not token.startswith(('--', '"')):
            out.append(token)
    return out


def source_errors(module, words):
    """The words of `module` that a reader of its statements should not have to check."""
    library, errors = module.split('.')[0], []
    for i, word in enumerate(words):
        after = words[i + 1] if i + 1 < len(words) else ''
        reads_json = library == 'EtnaVectors' and word in JSON_WORDS
        if word.split('.')[-1] in FORBIDDEN or (word.split('.')[0] == 'Lean' and not reads_json):
            errors.append(f'{module}: forbidden {word}')
        if word == '#' and after != '[':
            errors.append(f'{module}: forbidden #{after}')
        if word == 'set_option' and not (library == 'EtnaWitnesses' and after in WITNESS_OPTIONS):
            errors.append(f'{module}: forbidden option {after}')
        if word in ('theorem', 'example') and library in ('EtnaModel', 'EtnaStatements'):
            errors.append(f'{module}: {library} holds definitions, not a {word}')
    return errors


def package_errors(root):
    """Problems in the build settings, the sources and the import graph."""
    errors = []
    if tomllib.loads((root/'lakefile.toml').read_text()) != LAKEFILE:
        errors.append('lakefile.toml: unreviewed libraries, targets or options')
    if (root/'lean-toolchain').read_text().strip() != TOOLCHAIN:
        errors.append(f'lean-toolchain: expected {TOOLCHAIN}')
    imports = {}
    for path in sorted(root.rglob('*.lean')):
        parts = path.relative_to(root).with_suffix('').parts
        if parts[0] in ('.lake', 'scripts'):
            continue
        module, words = '.'.join(parts), tokens(path.read_text())
        if parts[0] not in LIBRARIES:
            errors.append(f'{module}: not in a library')
            continue
        errors += source_errors(module, words)
        imports[module] = [after for word, after in zip(words, words[1:]) if word == 'import']
        errors += [f'{module}: forbidden import {name}' for name in imports[module]
                   if name.split('.')[0] not in LIBRARIES[parts[0]] | {'Init', 'Std'}
                   and (parts[0], name) != ('EtnaVectors', JSON_IMPORT)]
    for library in LIBRARIES:
        reached, todo = set(), [library]
        while todo:
            module = todo.pop()
            if module not in reached:
                reached.add(module)
                todo += imports.get(module, [])
        errors += [f'{module}: not imported by {library}, so not built' for module in imports
                   if module.split('.')[0] == library and module not in reached]
    return errors


def rule_texts(spec):
    """The text that each rule ID covers, by the convention in rules/README.md: (is code, text)."""
    texts, lines = {}, spec.splitlines()
    for number, line in enumerate(lines):
        if code := CODE_MARKER.match(line):
            block = []
            for after in lines[number + 1:]:
                if not after.strip() or after.startswith('```') or CODE_MARKER.match(after):
                    break
                block.append(after)
            indent = min((len(b) - len(b.lstrip()) for b in block), default=0)
            texts[code[1]] = True, '\n'.join(b[indent:] for b in block)
        markers = list(INLINE_MARKER.finditer(line))
        for marker, after in zip(markers, markers[1:] + [None]):
            text = line[marker.end():after.start() if after else None].strip()
            if line.startswith('|'):  # a table row: `|` ends a cell and `\|` is a pipe in one
                cells = (cell.strip().replace(r'\|', '|') for cell in re.split(r'(?<!\\)\|', text))
                text = ' · '.join(filter(None, cells))
            texts[marker[1]] = False, text
    return texts


def digests(spec):
    """The SHA-256 of the text of each rule, which its evidence repeats."""
    texts = {rule: text for rule, (_, text) in rule_texts(spec).items()}
    if checks := LAND_CHECKS.search(spec):
        texts['LAND-6.1-10'] += checks[0]
    return {rule: hashlib.sha256(text.encode()).hexdigest() for rule, text in texts.items()}


def rules(root=ROOT, repo=REPO):
    """Each live rule of SPEC.md, in its order, with the reviewed theorems that reach it.

    A rule is `partial` when a theorem derives a general property of it, `supporting` when the
    theorems only restate a guard or a projection of the model, and `deferred` without evidence.
    """
    spec = (repo/SPEC).read_text()
    rows = {rule: dict(type=kind, title=title, section=section, status='deferred', theorems=[], reason='')
            for rule, kind, title, section in INDEX_ROW.findall((repo/INDEX).read_text()) if kind != 'retired'}
    marks = sorted((m.start(), m[1]) for pattern in (CODE_MARKER, INLINE_MARKER) for m in pattern.finditer(spec))
    order = [rule for _, rule in marks]
    if sorted(order) != sorted(rows):
        raise ValueError(f'SPEC.md and INDEX.md list different rules: {sorted(set(order) ^ set(rows))[:5]}')
    current, changed = digests(spec), []
    for rule, edge in json.loads((root/'spec-coverage.json').read_text())['evidence'].items():
        if rows.get(rule, {}).get('type') != 'rule':
            raise ValueError(f'evidence for {rule}, which is no live rule')
        if (set(edge) != {'status', 'textHash', 'reason', 'theorems'} or edge['status'] not in ('partial', 'supporting')
                or not edge['reason'].strip() or not edge['theorems']):
            raise ValueError(f'evidence for {rule} needs a status, a textHash, a reason and theorems')
        if edge['textHash'] != current[rule]:
            changed.append(f'{rule}: "textHash": "{current[rule]}"')
        rows[rule].update(edge)
    if changed:
        raise ValueError('SPEC.md changed rules that have evidence. Check that the reason still holds for each, then '
                         'update its entry in spec-coverage.json:\n' + '\n'.join(changed))
    return {rule: rows[rule] for rule in order}


def claim_errors(root):
    """Problems in the headline claims. The audit checks that each theorem proves its statement."""
    config = json.loads((root/'spec-coverage.json').read_text())
    return [f'claim {name}: needs its statement and named boundaries' for name, claim in config['claims'].items()
            if claim['statement'] != STATEMENTS + name or not claim['assumptions']
            or not set(claim['assumptions']) <= set(config['boundaries'])]


def check(root=ROOT, repo=REPO):
    try:
        errors = package_errors(root) + claim_errors(root)
        rules(root, repo)
    except (KeyError, OSError, ValueError) as error:
        return [str(error)]
    return errors


if __name__ == '__main__':
    found = check()
    print('\n'.join(found) if found else 'sources, imports and specification evidence: OK')
    sys.exit(bool(found))
