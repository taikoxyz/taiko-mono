#!/usr/bin/env python3
"""Run one production adapter and fail if its named conformance test did not execute."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

RUST_DRIVER = 'derivation::pipeline::shasta::pipeline::payload::boundary_vectors::unzen_boundary_vectors'
ADAPTERS = {
    'go-driver': ('TAIKO_DERIVATION_BOUNDARY_VECTORS', 'TestDerivationBoundaryVectors',
                  ['go', 'test', '-count=1', '-json', './packages/taiko-client/driver/chain_syncer/event/blocks_inserter']),
    'gaiko2': ('TAIKO_DERIVATION_FUZZ_CORPUS', 'TestSeededDerivationVectors',
               ['go', 'test', '-count=1', '-json', './internal/prover']),
    'rust-driver': ('TAIKO_BOUNDARY_CORPUS', RUST_DRIVER, ['cargo', 'test', '--locked', '-p', 'driver', '--lib']),
    'raiko2': ('TAIKO_DERIVATION_FUZZ_CORPUS', 'seeded_vectors_match_guest_proposal_path',
               ['cargo', 'test', '--locked', '-p', 'raiko2-guest-common', '--test', 'derivation_vectors']),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('adapter', choices=ADAPTERS)
    parser.add_argument('checkout', type=Path)
    parser.add_argument('corpus', type=Path)
    args = parser.parse_args()
    path = args.corpus.resolve(strict=True)
    names = [case['name'] for case in json.loads(path.read_bytes())['cases']]
    if not names or len(names) != len(set(names)):
        sys.exit('expected nonempty, unique cases')
    env, test, command = ADAPTERS[args.adapter]
    root = args.checkout.resolve(strict=True)
    if args.adapter == 'rust-driver':
        root = root / 'packages/taiko-client-rs'
    go = command[0] == 'go'
    flags = ['-run', f'^{test}$'] if go else ['--', '--include-ignored', '--exact', test]
    run = subprocess.run(command + flags, cwd=root, env={**os.environ, env: str(path)},
                         stdout=subprocess.PIPE, text=True)
    passed = []
    if go:
        for line in run.stdout.splitlines():
            event = json.loads(line)
            if event.get('Action') == 'pass' and 'Test' in event:
                passed.append(event['Test'])
            if event.get('Output') and (run.returncode or event['Action'] == 'fail'):
                print(event['Output'], end='')
        ok = sorted(passed) == sorted([test, *(f'{test}/{name}' for name in names)])
    else:
        print(run.stdout, end='')
        ok = (f'test {test} ... ok' in run.stdout.splitlines()
              and 'test result: ok. 1 passed; 0 failed; 0 ignored;' in run.stdout)
    if run.returncode or not ok:
        sys.exit(f'{args.adapter}: failed or incomplete test selection')
    print(f'{args.adapter}: {len(names)} cases passed')


if __name__ == '__main__':
    main()
