#!/usr/bin/env python3
"""Sample bounded post-Unzen Inbox proposals. Lean supplies all expected outputs."""
import argparse
import json
from pathlib import Path
import random

from generate_boundaries import FORKS, PROPOSER, block, source


def generate(seed, count):
    if not 0 <= seed < 2**64 or not 1 <= count <= 128:
        raise ValueError("expected a uint64 seed and 1 to 128 cases")
    rng = random.Random(seed)
    corpus = Path(__file__).with_name('manifest_cases.json')
    txs = [v['engine_tx_list_hex'] for v in json.loads(corpus.read_text())['cases']
           if v['name'] in ('signed_control', 'type2_control')]
    if len(txs) != 2:
        raise ValueError("missing signed transaction fixtures")
    cases = []
    for index in range(count):
        chain = rng.choice(sorted(FORKS))
        timestamp = FORKS[chain] + rng.randint(2000, 90000)
        anchor = rng.randint(128, 5000)
        gas = rng.randrange(12, 46) * 1_000_000
        parent = dict(number=rng.randint(10, 150), timestamp=timestamp, gas_limit=gas,
                      anchor_block_number=anchor)
        proposal = dict(timestamp=timestamp + rng.randint(20, 90), proposer=PROPOSER,
                        origin_block_number=anchor + rng.randint(10, 64),
                        proposal_id=rng.randint(8, 2**48 - 1),
                        basefee_sharing_pctg=rng.randint(0, 100))
        forced_count = rng.randrange(4)
        sources = []
        for i in range(forced_count + 1):
            forced = i < forced_count
            blocks = [block(timestamp + i + j + 1, anchor + j + 1, gas - 1_000_000,
                            txs=rng.choice(['c0', *txs]))
                      for j in range(1 if forced else rng.randint(1, 4))]
            # Vary extraction, forced cardinality and metadata independently of the oracle.
            kind = rng.randrange(8)
            if kind == 0:
                blocks[0]['timestamp'] = timestamp
            elif kind == 1 and forced:
                blocks.append(blocks[0].copy())
            elif kind == 2:
                blocks[0]['gas_limit'] = 1
            sources.append(source(blocks, forced=forced, offset=rng.choice([0, 1, 32, 64]),
                                  version=2 if kind == 3 else 1, has_blobs=kind != 4)[0])
        cases.append(dict(name=f'seed_{seed}_{index}', category='sequence', chain_id=chain,
                          parent=parent, proposal=proposal, sources=sources))
    return {'schema_version': 1, 'cases': cases}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seed', type=int, required=True)
    parser.add_argument('--cases', type=int, default=64)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    try:
        result = generate(args.seed, args.cases)
    except ValueError as exc:
        parser.error(str(exc))
    with args.output.open('x') as out:
        json.dump(result, out, separators=(',', ':'))
        out.write('\n')
