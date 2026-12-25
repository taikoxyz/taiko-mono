#!/usr/bin/env python3
"""Check the pinned Etna authorities, the theorem evidence edges and the headline claims.

The proof audit checks verification results. A clause marked partial has an edge from some
`property` or `constant` theorem; it is not proved.

Roles: `property` (Rule P: with every leading `∀`/hypothesis binder stripped, each atom of
the conclusion, split at `∧`/`∨`/`∃`, uses one of those binders and is not trivially true;
and derived: the proof uses an induction principle or a derived Etna theorem) and `constant`
(closed statement) edges make a clause partial; `supporting` (Rule P fails or not derived) and
`regression` edges never do. A headline claim needs a `property` theorem.
The role text is not trusted: the proof audit (scripts/EtnaAudit.lean, checkContract)
checks each `property`/`supporting` role both ways against the kernel type and proof term.

spec-coverage.json names the reviewed commit and the SHA-256 of each authority, which is checked
byte for byte in the working tree. Every theorem cites at least one of their clauses. `claims`
links each headline statement in EtnaStatements to its theorem;
packages/formal/scripts/statement_gate.py reads the same links.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[2]
SPEC_DIR = 'packages/protocol/docs/etna'
SPEC_PATH = SPEC_DIR+'/SPEC.md'
ACCEPTANCE_PATH = SPEC_DIR+'/ACCEPTANCE.md'
ANCHORLESS_PATH = SPEC_DIR+'/ANCHORLESS.md'
SWITCH_PATH = SPEC_DIR+'/SWITCH.md'
INDEX_PATH = SPEC_DIR+'/rules/INDEX.md'
CONFIG = 'spec-coverage.json'
STATEMENTS = 'Etna.Design.Statements.'
# Clause authority -> language tag of its clause IDs.
AUTHORITIES = {SPEC_PATH: 'current_en', ACCEPTANCE_PATH: 'current_acceptance',
               ANCHORLESS_PATH: 'current_anchorless', SWITCH_PATH: 'current_switch'}
PINNED = (*AUTHORITIES, INDEX_PATH)
ROLES = {'property', 'constant', 'supporting', 'regression'}
PARTIAL_ROLES = {'property', 'constant'}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def normalized(text):
    return ' '.join(text.split())


# Rule-reference markers (packages/protocol/docs/etna/rules/README.md) are citation
# handles, not clause text: an inline `**[LAND-6.1-1]** ` prefix, or a `// [ENC-A-6]` line above
# a definition-block line. They are removed before clauses are read, so adding or moving a
# marker changes neither a clause identity nor a `spec L…` line number. The pin covers the raw
# bytes, markers included.
MARKER_ID = r'[A-Z][A-Z0-9]*-[0-9.ABC]+-[0-9]+[a-z]?'
INLINE_MARKER = re.compile(r'\*\*\['+MARKER_ID+r'\]\*\* ?')
CODE_MARKER_LINE = re.compile(r'^[ \t]*// \['+MARKER_ID+r'\][ \t]*\n', re.M)


def strip_markers(text):
    return INLINE_MARKER.sub('', CODE_MARKER_LINE.sub('', text))


def clauses(text, language):
    """Content IDs survive unrelated line insertions; line ranges are derived locations.

    Equal content gets an occurrence suffix. Changing clause text requires a reviewed
    new link; it is never silently matched by line number or fuzzy similarity.
    """
    lines = text.splitlines()
    if '<content>' in lines:
        start, end = lines.index('<content>')+1, lines.index('</content>')
    else:
        start, end = 0, len(lines)
    section, result, pending, counts = 'preamble', [], [], Counter()
    fence = False

    def flush():
        if not pending:
            return
        first, last = pending[0][0], pending[-1][0]
        raw = '\n'.join(line for _, line in pending)
        key = language.upper()+'-'+digest(normalized(raw).encode())[:16]
        counts[key] += 1
        identity = key if counts[key] == 1 else key+'-'+str(counts[key])
        result.append(dict(id=identity,language=language,section=section,start_line=first,
                           end_line=last,text_sha256=digest(raw.encode()),summary=raw[:180]))
        pending.clear()

    for i in range(start, end):
        line = lines[i]
        heading = re.match(r'^#{1,6} (.+)', line)
        if not fence and heading:
            flush()
            section = heading[1]
        elif not fence and (not line.strip() or re.fullmatch(r'</?(?:toggle|details)[^>]*>|<summary>.*</summary>|<table-of-contents />', line.strip())):
            flush()
        else:
            if not fence and (re.match(r'^\s*(?:[-*] |[0-9]+\. )', line) or line.startswith('|')):
                flush()
            pending.append((i+1,line))
            if line.startswith('```'):
                fence = not fence
                if not fence:
                    flush()
    flush()
    return result


def content_key(identity):
    """`EN-<digest>` without the order-based `-N` duplicate suffix."""
    return '-'.join(identity.split('-')[:2])


def load_config(root=ROOT):
    config = json.loads((root/CONFIG).read_text())
    if config.get('schema_version') != 5:
        raise ValueError('unsupported coverage schema')
    if not re.fullmatch(r'[0-9a-f]{40}', config.get('commit', '')):
        raise ValueError('the reviewed specification requires a full Git commit')
    if set(config.get('sources', {})) != set(PINNED):
        raise ValueError(f'sources must pin exactly {", ".join(PINNED)}')
    return config


def pinned_text(config, path, repo=REPO):
    data = (repo/path).read_bytes()
    if digest(data) != config['sources'][path]:
        raise ValueError(f'digest mismatch: {path} differs from the revision reviewed at {config["commit"]}; '
                         f'review the evidence edges, then update {CONFIG}')
    return data.decode()


def source_rows(root=ROOT, repo=REPO):
    config = load_config(root)
    texts = {path: pinned_text(config, path, repo) for path in PINNED}
    result = []
    for path, language in AUTHORITIES.items():
        rows = clauses(strip_markers(texts[path]), language)
        for row in rows:
            row['path'] = path
        result.extend(rows)
    return result


def inventory(root=ROOT, repo=REPO):
    """Validate the authorities, the theorem edges and the headline claims."""
    spec = load_config(root)
    rows = source_rows(root, repo)
    ids = {r['id'] for r in rows}
    if len(ids) != len(rows):
        raise ValueError('duplicate content identity')
    entries = json.loads((root/'manifests/design.json').read_text())['theorems']
    names = [e['declaration'] for e in entries]
    if len(names) != len(set(names)):
        raise ValueError('duplicate theorem identity')
    links = {source:[] for source in ids}
    roles = {}
    for entry in entries:
        name, role, sources = entry['declaration'], entry['role'], entry['sources']
        if role not in ROLES:
            raise ValueError(f'unknown theorem role {role!r}: {name}')
        if len(sources) != len(set(sources)) or not sources:
            raise ValueError(f'empty or duplicate theorem source list: {name}')
        for source in sources:
            if source not in ids:
                raise ValueError(f'unknown theorem source {source}: {name}')
        if not entry['scope'].strip():
            raise ValueError(f'theorem scope required: {name}')
        roles[name] = role
        for source in sources:
            links[source].append(name)
    pending = spec['design_pending']
    if len(pending) != len(set(pending)):
        raise ValueError('duplicate design-pending source')
    for source in pending:
        if source not in ids:
            raise ValueError(f'unknown design-pending source {source}')
    # Equal normalized text gets order-based `-N` IDs; deleting an earlier copy would
    # silently rebind a reviewed edge, so linked/pending clauses must be unique text.
    base = Counter(content_key(r['id']) for r in rows)
    for row in rows:
        if (links[row['id']] or row['id'] in pending) and base[content_key(row['id'])] > 1:
            raise ValueError(f'clause {row["id"]} has edges/design-pending status but its normalized text is '
                             f'duplicated in the snapshot; its content ID is order-dependent: {sorted(links[row["id"]])}')
    for row in rows:
        row['theorems'] = sorted(links[row['id']])
        row['status'] = ('design-pending' if row['id'] in pending else
                         'partial' if any(roles[n] in PARTIAL_ROLES for n in row['theorems']) else 'deferred')
    headline = {e['type']:e for e in entries if e['type'].startswith('Statements.')}
    if set(headline) != {'Statements.'+name for name in spec['claims']}:
        raise ValueError(f'claims must name exactly the theorems stated in EtnaStatements: '
                         f'{sorted(set(headline)^{"Statements."+name for name in spec["claims"]})}')
    for name, claim in spec['claims'].items():
        entry = headline['Statements.'+name]
        if claim['statement'] != STATEMENTS+name or claim['theorem'] != entry['declaration']:
            raise ValueError(f'claim {name} must link {STATEMENTS+name} to {entry["declaration"]}')
        if entry['role'] != 'property':
            raise ValueError(f'claim {name} requires a general property theorem: {entry["declaration"]} is {entry["role"]}')
        if not claim['assumptions'] or any(b not in spec['boundaries'] for b in claim['assumptions']):
            raise ValueError(f'named boundaries required in claim {name}')
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root',type=Path,default=ROOT)
    parser.add_argument('--repo',type=Path,default=REPO)
    args = parser.parse_args()
    try:
        rows = inventory(args.root, args.repo)
        print(f'Validated {len(rows)} Etna clauses (SPEC/ACCEPTANCE/ANCHORLESS/SWITCH): '
              +str(dict(Counter(r['status'] for r in rows))))
        return 0
    except (ValueError,KeyError,OSError,TypeError) as exc:
        print('spec coverage failed: '+str(exc),file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
