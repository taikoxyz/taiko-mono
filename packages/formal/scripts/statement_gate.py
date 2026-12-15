#!/usr/bin/env python3
"""Pin what a formal package's headline theorems mean, and compare it with a base revision.

Python 3.11+, standard library only. Needs the package's Lean toolchain (4.35.0 or later, which
bundles `leanexport` and `lake comparator`) and, for `compare`, bubblewrap (`bwrap`), the sandbox
`lake comparator` builds and checks the judged code in.

lock PACKAGE [--write]
    Hash the `leanexport` of the headline statement definitions that spec-coverage.json names.
    The export holds each statement and every definition it uses, down to the core library, so
    the hash changes whenever what a headline theorem means changes, including through a model
    definition. statements.lock.json records the hash; a stale or missing lock fails.

compare BASE HEAD
    Judge HEAD against BASE with `lake comparator`: BASE's headline theorem names exist in HEAD
    and prove the same statements, every definition those statements use is unchanged, HEAD's
    proofs use only propext, Classical.choice and Quot.sound, and Lean's kernel accepts them.
    BASE is built with HEAD's toolchain, so both exports come from one compiler; `lake
    comparator` builds HEAD itself, inside its sandbox. A statement difference passes only when
    HEAD's statements.lock.json differs from BASE's, which declares the revision in a file that
    needs code-owner review; HEAD alone must then still pass the axiom and kernel checks.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

LOCK = 'statements.lock.json'
MIN_TOOLCHAIN = (4, 35, 0)
TOOLCHAIN = re.compile(r'leanprover/lean4:v(\d+)\.(\d+)\.(\d+)')
AXIOMS = ['propext', 'Classical.choice', 'Quot.sound']
# The constants `lake comparator` exports besides the theorems and axioms (Lake.Check's
# builtinTargets for a permitted Quot.sound, then its primitiveTargets). The challenge export
# must hold them too.
KERNEL_TARGETS = ('Quot Quot.mk Quot.lift Quot.ind Nat.add Nat.sub Nat.mul Nat.pow Nat.gcd '
                  'Nat.div Nat.mod Nat.beq Nat.ble Nat.land Nat.lor Nat.xor Nat.shiftLeft '
                  'Nat.shiftRight String.ofList Char.ofNat List eagerReduce Nat String String.mk '
                  'Char optParam autoParam semiOutParam outParam').split()


class GateError(Exception):
    """The package cannot be judged as it stands."""


def toolchain(package):
    text = (package / 'lean-toolchain').read_text().strip()
    match = TOOLCHAIN.fullmatch(text)
    if not match or tuple(map(int, match.groups())) < MIN_TOOLCHAIN:
        raise GateError(f'{package}: lean-toolchain must name a Lean release 4.35.0 or later, '
                        f'not {text!r}')
    return text


def library(package, suffix):
    """The package's one Lean library whose name ends with suffix."""
    config = tomllib.loads((package / 'lakefile.toml').read_text())
    names = [lib['name'] for lib in config['lean_lib'] if lib['name'].endswith(suffix)]
    if len(names) != 1:
        raise GateError(f'{package}: expected one {suffix} library, found {names}')
    return names[0]


def claims(package):
    """The headline statement and theorem names, in spec-coverage.json order."""
    links = json.loads((package / 'spec-coverage.json').read_text())['claims'].values()
    return [c['statement'] for c in links], [c['theorem'] for c in links]


def lake(package, *args):
    """Run lake in package, whose lean-toolchain elan follows. A Lean panic aborts."""
    return subprocess.run(['lake', *args], cwd=package, capture_output=True,
                          env={**os.environ, 'LEAN_ABORT_ON_PANIC': '1'})


def export(package, module, names):
    """Build module and return the leanexport of names and everything they use."""
    for args in [('build', module), ('env', 'leanexport', module, '--', *names)]:
        result = lake(package, *args)
        if result.returncode:
            raise GateError(f'{package}: lake {" ".join(args[:3])} failed:\n'
                            f'{(result.stdout + result.stderr).decode()[-3000:]}')
    return result.stdout


def closure(package):
    """The lock that the package's current sources produce."""
    statements, _ = claims(package)
    data = export(package, library(package, 'Statements'), statements)
    return {'toolchain': toolchain(package), 'statements': statements,
            'sha256': hashlib.sha256(data).hexdigest()}


def read_lock(package):
    path = package / LOCK
    return json.loads(path.read_text()) if path.is_file() else None


def lock(package, write):
    current = closure(package)
    if write:
        (package / LOCK).write_text(json.dumps(current, indent=2) + '\n')
        print(f'wrote {package / LOCK}')
        return 0
    if read_lock(package) != current:
        print(f'{package / LOCK} is stale or missing: a headline statement, or a definition one '
              'uses, changed. Review the change, then rewrite the lock with '
              f'`python3 {Path(__file__).name} lock <package> --write`.')
        return 1
    print(f'{LOCK}: matches the exported headline statements')
    return 0


def judge(base, head, theorems):
    """lake comparator's verdict on head against base as (accepted, output)."""
    with tempfile.TemporaryDirectory() as temp:
        temp = Path(temp)
        challenge = temp / 'challenge'
        shutil.copytree(base, challenge, ignore=shutil.ignore_patterns('.lake'))
        (challenge / 'lean-toolchain').write_text(toolchain(head) + '\n')
        proofs = library(challenge, 'Proofs')
        try:
            data = export(challenge, proofs, [*KERNEL_TARGETS, *theorems, *AXIOMS])
        except GateError as exc:
            return False, f'the base revision does not build with the head toolchain: {exc}'
        (temp / 'challenge.ndjson').write_bytes(data)
        (temp / 'comparator.json').write_text(json.dumps({
            'challenge_module': proofs, 'solution_module': library(head, 'Proofs'),
            'theorem_names': theorems, 'permitted_axioms': AXIOMS}))
        result = lake(head, 'comparator', '--config', str(temp / 'comparator.json'),
                      '--challenge-from-export', str(temp / 'challenge.ndjson'))
    output = (result.stdout + result.stderr).decode().strip()
    if result.returncode not in (0, 1):
        raise GateError(f'lake comparator could not start:\n{output}')
    return result.returncode == 0, output


def compare(base, head):
    head_lock = read_lock(head)
    if head_lock != closure(head):
        print(f'{head / LOCK} is stale or missing; review the statement change and rewrite it '
              'with `lock --write`.')
        return 1
    _, theorems = claims(base)
    accepted, output = judge(base, head, theorems)
    print(output)
    if accepted:
        print(f'{head.name}: the headline theorems prove the base revision\'s statements')
        return 0
    base_lock = read_lock(base)
    if base_lock is None or base_lock == head_lock:
        print(f'::error title=Statement drift::{head.name}: the headline theorems no longer match '
              f'the base revision and {LOCK} does not declare a revision.')
        return 1
    # The declared revision excuses only the statement difference: HEAD alone must still pass
    # the comparator's axiom and kernel checks.
    accepted, own = judge(head, head, theorems)
    print(own)
    if not accepted:
        print(f'::error title=Statement check::{head.name}: the head revision fails the '
              'comparator against itself.')
        return 1
    print(f'::warning title=Statement revision::{head.name}: the headline statements differ '
          f'from the base revision, as {LOCK} declares. Code owners must review the change.')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    locking = commands.add_parser('lock', help='check or rewrite statements.lock.json')
    locking.add_argument('package', type=Path)
    locking.add_argument('--write', action='store_true')
    comparing = commands.add_parser('compare', help='judge HEAD against BASE')
    comparing.add_argument('base', type=Path)
    comparing.add_argument('head', type=Path)
    args = parser.parse_args()
    try:
        if args.command == 'lock':
            return lock(args.package.resolve(), args.write)
        return compare(args.base.resolve(), args.head.resolve())
    except (GateError, OSError, KeyError, TypeError, ValueError) as exc:
        print(f'statement gate: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
