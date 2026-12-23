"""Executable validator-set regressions and semantic mutation checks."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ValidatorStateTests(unittest.TestCase):
    def test_pinned_validator_transitions(self):
        result = subprocess.run(['lake', 'env', 'lean', 'tests/ValidatorState.lean'],
                                cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout + result.stderr, '')

    @unittest.skipUnless(os.environ.get('ETNA_FULL_TESTS') == '1', 'slow semantic mutations')
    def test_semantic_mutations_are_rejected(self):
        model = (ROOT / 'EtnaModel/ValidatorState.lean').read_text()
        fixture = (ROOT / 'tests/ValidatorState.lean').read_text().replace(
            'import EtnaModel.ValidatorState', '')
        mutants = [
            ('hplus1', '⟨s.height+1,s.next,next,s.current⟩', '⟨s.height+1,next,next,s.current⟩'),
            ('address_order', 'a.address ≤ b.address', 'b.address ≤ a.address'),
            ('duplicate_update', '(changes.map Validator.address).Nodup ∧ ', ''),
            ('unknown_removal', 'set.any (·.address == c.address)', 'True'),
            ('total_power', 'total xs ≤ maxPower ∧ ', ''),
            ('empty_genesis', 'if xs = [] then none else ', ''),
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
