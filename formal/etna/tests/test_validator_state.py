"""Executable validator-state regressions, the committed vectors and semantic mutation checks."""
import importlib.util
import json
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('validator_vectors', ROOT/'scripts/check_current_vectors.py')
vectors = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vectors)


class ValidatorStateTests(unittest.TestCase):
    def test_pinned_validator_transitions(self):
        result = subprocess.run(['lake', 'env', 'lean', 'tests/ValidatorState.lean'],
                                cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout + result.stderr, '')

    def test_vectors_are_fresh(self):
        self.assertEqual(vectors.check(), 6)

    def test_validator_state_observables(self):
        data = json.loads((vectors.DIRECTORY/'validator_state.json').read_text())
        self.assertEqual(data['schema'], 'etna-current-validator-state-1')
        rows = {v['id']:v['expect'] for v in data['vectors']}
        self.assertEqual(len(rows), 10)
        # CometBFT by hand: NewValidatorSet increments once (priorities += power, the highest
        # proposes and pays the total 60); NextValidators increments once more.
        genesis = rows['genesis-unequal-rotation']['states'][0]
        self.assertEqual(genesis['current'], {'members': [[3,30,-30],[2,20,20],[1,10,10]], 'proposer': 3})
        self.assertEqual(genesis['next'], {'members': [[3,30,0],[2,20,-20],[1,10,20]], 'proposer': 2})
        # Equal powers order and tie-break by address: 2, 4, 9.
        tied = rows['equal-power-address-order']['states'][0]['current']
        self.assertEqual(([m[0] for m in tied['members']], tied['proposer']), ([2,4,9], 2))
        # H's updates join NextValidators at H+1 and sign from H+2.
        added = rows['addition-signs-at-h-plus-2']['states']
        self.assertEqual([[m[0] for m in s['current']['members']] for s in added], [[1,2],[1,2],[1,2,3],[1,2,3]])
        self.assertEqual([s['height'] for s in added], [5,6,7,8])
        self.assertEqual([m[0] for m in added[1]['next']['members']], [1,2,3])
        removed = rows['removal-and-power-change']['states'][2]['current']['members']
        self.assertEqual([m[:2] for m in removed], [[3,30],[2,25]])
        for name, index in [('duplicate-update-rejected',2),('unknown-removal-rejected',1),
                            ('empty-set-rejected',1),('genesis-zero-power-rejected',0),
                            ('total-power-overflow-rejected',1)]:
            self.assertEqual(rows[name]['rejectedAt'], index, name)
            self.assertEqual(len(rows[name]['states']), index, name)
        for name in ['genesis-unequal-rotation','equal-power-address-order','addition-signs-at-h-plus-2',
                     'removal-and-power-change','same-power-update']:
            self.assertIsNone(rows[name]['rejectedAt'], name)

    @unittest.skipUnless(os.environ.get('ETNA_FULL_TESTS') == '1', 'slow semantic mutations')
    def test_semantic_mutations_are_rejected(self):
        model = (ROOT / 'EtnaModel/ValidatorState.lean').read_text()
        fixture = (ROOT / 'tests/ValidatorState.lean').read_text().replace(
            'import EtnaModel.ValidatorState', '')
        mutants = [
            ('hplus1', 'return ⟨s.height+1,s.next,next,s.current⟩',
             'return ⟨s.height+1,next,next,s.current⟩'),
            ('genesis_next', 'let next ← increment current 1', 'let next := current'),
            ('new_member_penalty', 'let before := total s.members+added-replaced',
             'let before := total s.members+added-replaced-'
             '(s.members.filter (fun v => changes.any (fun c => c.address == v.address && c.power == 0))'
             ' |>.map Validator.power |>.sum)'),
            ('rescale_division', 'priority := truncate v.priority ratio',
             'priority := v.priority / ratio'),
            ('average_division', '(xs.map Validator.priority).sum / xs.length',
             'truncate (xs.map Validator.priority).sum xs.length'),
        ]
        for name, old, new in mutants:
            with self.subTest(name=name):
                self.assertEqual(model.count(old), 1, old)
                changed = model.replace(old, new).replace('ValidatorState', 'ValidatorStateMutation')
                evidence = fixture.replace('ValidatorState', 'ValidatorStateMutation')
                for source, should_pass in ((changed, True), (changed + '\n' + evidence, False)):
                    with tempfile.NamedTemporaryFile(dir=ROOT / '.scratch', suffix='.lean',
                                                     mode='w') as file:
                        file.write(source)
                        file.flush()
                        result = subprocess.run(['lake', 'env', 'lean', file.name], cwd=ROOT,
                                                capture_output=True, text=True, timeout=120)
                    output = result.stdout + result.stderr
                    if should_pass:
                        self.assertEqual(result.returncode, 0, output)
                    else:
                        self.assertNotEqual(result.returncode, 0, 'semantic mutant survived')
                        first = next(line for line in output.splitlines() if 'error:' in line)
                        for accidental in ('already been declared', 'unknown module prefix',
                                           'unexpected token', 'Unknown identifier'):
                            self.assertNotIn(accidental, first)


if __name__ == '__main__':
    unittest.main()
