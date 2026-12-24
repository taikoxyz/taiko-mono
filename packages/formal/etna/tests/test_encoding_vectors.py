"""The committed appendix A encoding vectors, recomputed from the specification's text.

The Lean generator computes every expectation from the model; this test reads the same inputs
and recomputes them from SPEC.md's wording with Python's integers and `base64`, so a model or
generator slip shows up as a disagreement."""
import base64
import importlib.util
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
DIRECTORY = ROOT.parents[2]/'testdata/etna_current_conformance'
SPEC = ROOT.parents[2]/'packages/protocol/docs/etna/SPEC.md'
P = 2**256 - 2**32 - 977
MAX_POWER = (2**63 - 1)//8
_spec = importlib.util.spec_from_file_location('current_vectors', ROOT/'scripts/check_current_vectors.py')
VECTORS = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(VECTORS)


def load(name):
    return json.loads((DIRECTORY/name).read_text())


def raw(text):
    assert text.startswith('0x'), text
    return bytes.fromhex(text[2:])


def number(text):
    return int.from_bytes(raw(text), 'big')


def word(n):
    return n.to_bytes(32, 'big')


def tag(text):
    return text.encode('ascii').ljust(32, b'\0')


def valid_key(key):
    """STAKE-4.1-6/8 through ENC-A-48: prefix 2 or 3, x below p, and a point that recompresses."""
    ck_prefix, x = key >> 256, key % 2**256
    if ck_prefix not in (2, 3) or x >= P:
        return False
    a = (x**3 + 7) % P
    y0 = pow(a, (P + 1)//4, P)
    if y0*y0 % P != a:
        return False
    y = y0 if y0 % 2 == ck_prefix - 2 else P - y0
    return y < P and y % 2 == ck_prefix - 2 and (y*y - x**3 - 7) % P == 0


class EncodingVectorTests(unittest.TestCase):
    def test_vectors_are_fresh(self):
        self.assertEqual(VECTORS.check(), 7)

    def test_rule_ids_exist(self):
        spec = SPEC.read_text()
        for name in ['extra_data.json', 'snapshot_seats.json', 'miss_bitmap.json',
                     'fallback_keys.json', 'chain_id.json', 'min_stake.json', 'key_allowed.json']:
            text = (DIRECTORY/name).read_text()
            for rule in set(re.findall(r'"([A-Z]+-[0-9A-Z.]+-[0-9]+[a-z]?)"', text)):
                self.assertIn(f'[{rule}]', spec, (name, rule))

    def test_min_stake(self):
        data = load('min_stake.json')
        self.assertEqual(data['schema'], 'etna-current-min-stake-1')
        topic = '0x47ab46f2c8d4258304a2f5551c1cbdb6981be49631365d1ba7191288a73f39ef'
        self.assertIn(topic, SPEC.read_text())
        self.assertEqual([v['id'] for v in data['vectors']],
                         ['not-owner', 'below-vp-unit', 'vp-unit', 'unchanged', 'raise', 'uint256-max'])
        for case in data['vectors']:
            value = number(case['value'])
            self.assertEqual(raw(case['calldata']), bytes.fromhex('8c80fd90') + word(value))
            accepted = case['caller'] == data['owner'] and value >= number(data['vpUnit'])
            minimum = case['value'] if accepted else data['minStake']
            events = []
            if accepted:
                events.append({'event': 'MinStakeUpdated', 'topics': [topic], 'data': case['value']})
            seats = []
            for seat, (bond, balance) in enumerate(data['seats']):
                if number(balance) < number(minimum):
                    events.append({'event': 'SeatReleased', 'bondId': bond, 'seat': seat})
                    seats.append(None)
                else:
                    seats.append(bond)
            self.assertEqual(case['expect'], {'accepted': accepted, 'minStake': minimum,
                                              'events': events, 'seats': seats}, case['id'])

    def test_key_allowed(self):
        data = load('key_allowed.json')
        self.assertEqual(data['schema'], 'etna-current-key-allowed-1')
        topic = '0xb00349a2d43d6498408e3264e01b929cab36195bcb35f0eb29944ba148e2e671'
        self.assertIn(topic, SPEC.read_text())
        self.assertEqual([v['id'] for v in data['vectors']],
                         ['disabled', 'disabled-owner', 'owner-not-registrar', 'allow', 'repeat',
                          'remove'])
        for case in data['vectors']:
            key = word(number(case['ckAddr']))
            flag = word(case['allowed'])
            self.assertEqual(raw(case['calldata']), bytes.fromhex('b4dfd83b') + key + flag)
            accepted = number(case['registrar']) != 0 and case['caller'] == case['registrar']
            event = {'event': 'KeyAllowedSet', 'topics': [topic, '0x' + key.hex()],
                     'data': '0x' + flag.hex()}
            self.assertEqual(case['expect'], {
                'accepted': accepted,
                'keyAllowed': case['allowed'] if accepted else case['prior'],
                'events': [event] if accepted else [],
            }, case['id'])

    def test_extra_data(self):
        data = load('extra_data.json')
        self.assertEqual(data['schema'], 'etna-current-extra-data-1')
        accepted = 0
        for case in data['vectors']:
            b, expect = raw(case['extraData']), case['expect']
            reasons = (['length'] if len(b) != 29 else []) + (['first-byte'] if b[:1] != b'\x64' else [])
            self.assertEqual((expect['valid'], expect['reasons']), (not reasons, reasons), case['id'])
            if reasons:
                continue
            accepted += 1
            generation = int.from_bytes(b[1:7], 'big')
            anchor = int.from_bytes(b[7:13], 'big')
            bitmap = int.from_bytes(b[13:29], 'big')
            self.assertEqual((expect['generation'], expect['anchorNumber'], number(expect['missBitmap'])),
                             (generation, anchor, bitmap), case['id'])
            # ENC-A-10c by byte position: seat 0 is the low bit of byte 28, seat 127 the high bit of byte 13.
            seats = [s for s in range(128) if b[28 - s//8] >> (s % 8) & 1]
            self.assertEqual(expect['missedSeats'], seats, case['id'])
            calldata = bytes.fromhex('ea987592') + word(generation) + word(bitmap)
            self.assertEqual(raw(expect['onBlockStartCalldata']), calldata, case['id'])
            self.assertEqual(len(calldata), 68)
        self.assertEqual((accepted, len(data['vectors'])), (9, 19))

    def test_snapshot_records(self):
        data = load('snapshot_seats.json')
        self.assertEqual(data['schema'], 'etna-current-snapshot-seats-1')
        for case in data['records']:
            word1, word2, expect = number(case['word1']), number(case['word2']), case['expect']
            fits = word2 >> 72 == 0
            self.assertEqual((expect['empty'], expect['fits']), (word1 == word2 == 0, fits), case['id'])
            if fits and (word1 or word2):
                self.assertEqual((expect['ckPrefix'], number(expect['ckX']), number(expect['power'])),
                                 (word2 & 0xff, word1, word2 >> 8 & (2**64 - 1)), case['id'])
                self.assertEqual(len(raw(expect['power'])), 8)

    def test_snapshot_candidates(self):
        data = load('snapshot_seats.json')
        for case in data['snapshots']:
            expect = case['expect']
            records = {s: (number(w1), number(w2)) for s, w1, w2 in case['records']}
            self.assertEqual(len(records), len(case['records']))
            self.assertTrue(all(s < 128 and w != (0, 0) for s, w in records.items()))
            used = [records[s] for s in sorted(records)]
            members = [((w2 & 0xff) << 256 | w1, w2 >> 8) for w1, w2 in used if w2 >> 72 == 0]
            reasons = ((['width'] if any(w2 >> 72 for _, w2 in used) else []) +
                       (['empty'] if not used else []) +
                       (['zero-power'] if any(power == 0 for _, power in members) else []) +
                       (['invalid-key'] if not all(valid_key(key) for key, _ in members) else []) +
                       (['duplicate-key'] if len({key for key, _ in members}) != len(members) else []) +
                       (['power-sum'] if sum(power for _, power in members) > MAX_POWER else []))
            self.assertEqual((expect['valid'], expect['reasons']), (not reasons, reasons), case['id'])
            if reasons:
                self.assertIsNone(expect['members'], case['id'])
            else:
                self.assertEqual([[number(k), number(p)] for k, p in expect['members']],
                                 [[k, p] for k, p in members], case['id'])
                self.assertTrue(all(len(raw(k)) == 33 for k, _ in expect['members']))
        rows = {case['id']: case for case in data['snapshots']}
        self.assertEqual(len(rows['all-128-seats']['expect']['members']), 128)
        self.assertEqual(rows['power-at-max']['expect']['valid'], True)
        self.assertEqual(rows['power-sum-over-max']['expect']['reasons'], ['power-sum'])

    def test_miss_bitmap(self):
        data = load('miss_bitmap.json')
        self.assertEqual(data['schema'], 'etna-current-miss-bitmap-1')
        for case in data['vectors']:
            bitmap = 0
            if not case['firstBlock']:
                for _, flag, live in case['validators']:
                    value = number(live)
                    # CONS-3.4-7a: missing unless BLOCK_ID_FLAG_COMMIT (2); a seat needs holdsSeat = 1,
                    # seat below 128 and no bit from bit 16 up.
                    if flag != 2 and value & 0xff == 1 and value >> 8 & 0xff < 128 and value >> 16 == 0:
                        bitmap |= 1 << (value >> 8 & 0xff)
            self.assertEqual(raw(case['expect']['missBitmap']), bitmap.to_bytes(16, 'big'), case['id'])
            self.assertEqual(case['expect']['missedSeats'], [s for s in range(128) if bitmap >> s & 1])
            self.assertTrue(all(len(raw(a)) == 20 for a, _, _ in case['validators']))
        rows = {case['id']: case['expect'] for case in data['vectors']}
        self.assertEqual(rows['all-128-absent']['missBitmap'], '0x' + 'ff'*16)
        self.assertEqual(rows['words-without-a-seat']['missedSeats'], [9])

    def test_fallback_keys(self):
        data = load('fallback_keys.json')
        self.assertEqual(data['schema'], 'etna-current-fallback-keys-1')
        for case in data['vectors']:
            keys = [number(k) for k in case['keys']]
            self.assertTrue(all(len(raw(k)) == 33 for k in case['keys']))
            reasons = ((['empty'] if not keys else []) + (['too-many'] if len(keys) > 128 else []) +
                       (['not-ascending'] if any(a >= b for a, b in zip(keys, keys[1:])) else []) +
                       (['invalid-key'] if not all(valid_key(k) for k in keys) else []))
            expect = case['expect']
            self.assertEqual((expect['valid'], expect['reasons']), (not reasons, reasons), case['id'])
            if reasons:
                self.assertIsNone(expect['preimage'], case['id'])
                continue
            preimage = tag('ETNA_FALLBACK_KEYS_V1') + word(0x40) + word(len(keys)) + b''.join(
                word(k >> 256) + word(k % 2**256) for k in keys)
            self.assertEqual(raw(expect['preimage']), preimage, case['id'])
            self.assertEqual(len(preimage), 32*(3 + 2*len(keys)))
        sizes = {case['id']: len(raw(case['expect']['preimage'])) for case in data['vectors']
                 if case['expect']['valid']}
        self.assertEqual((sizes['one-key'], sizes['128-keys']), (160, 8288))  # ENC-A-36a's sizes

    def test_chain_id(self):
        data = load('chain_id.json')
        self.assertEqual(data['schema'], 'etna-current-chain-id-1')
        for case in data['domains']:
            preimage = (tag('ETNA_COMET_DOMAIN_V1') + word(number(case['l1ChainId'])) +
                        word(number(case['l2ChainId'])) + word(number(case['inbox'])) +
                        word(case['generation']))
            self.assertEqual(len(raw(case['inbox'])), 20)
            self.assertEqual(raw(case['expect']['preimage']), preimage, case['id'])
        for case in data['chainIds']:
            digest = raw(case['chainDomain'])
            self.assertEqual(len(digest), 32)
            chain_id = 'etna-' + base64.urlsafe_b64encode(digest).decode('ascii').rstrip('=')
            self.assertEqual(case['expect']['chainId'], chain_id, case['id'])
            self.assertEqual(len(chain_id), 48)


if __name__ == '__main__':
    unittest.main()
