"""End-to-end tests of statement_gate.py on a three-library fixture, with the formal packages'
Lean toolchain and the real `lake comparator` (bubblewrap required)."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'statement_gate.py'
spec = importlib.util.spec_from_file_location('statement_gate', SCRIPT)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

FIXTURE = {
    'lean-toolchain': (SCRIPT.parents[1] / 'derivation' / 'lean-toolchain').read_text(),
    'lakefile.toml': 'name = "fixture"\nversion = "0.1.0"\n'
                     'defaultTargets = ["FixModel", "FixStatements", "FixProofs"]\n'
                     + ''.join(f'\n[[lean_lib]]\nname = "{n}"\n'
                               for n in ['FixModel', 'FixStatements', 'FixProofs']),
    'lake-manifest.json': json.dumps({'version': '1.2.0', 'packagesDir': '.lake/packages',
                                      'packages': [], 'name': 'fixture', 'lakeDir': '.lake',
                                      'fixedToolchain': False}),
    'spec-coverage.json': json.dumps({'claims': {'Claim': {'statement': 'Fix.Claim',
                                                           'theorem': 'Fix.claim'}}}),
    'FixModel.lean': 'namespace Fix\ndef double (n : Nat) : Nat := n + n\nend Fix\n',
    'FixStatements.lean': 'import FixModel\nnamespace Fix\n'
                          'def Claim : Prop := ∀ n, double n = 2 * n\nend Fix\n',
    'FixProofs.lean': 'import FixStatements\nnamespace Fix\n'
                      'theorem claim : Claim := by unfold Claim double; intro n; omega\nend Fix\n',
}
ALTERED_DEPENDENCY = {'FixModel.lean': FIXTURE['FixModel.lean'].replace('n + n', '2 * n')}
ALTERED_STATEMENT = {'FixStatements.lean': FIXTURE['FixStatements.lean'].replace('= 2 * n', '≥ n')}


def run(action, *args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = action(*args)
    return code, out.getvalue()


class StatementGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.base = cls.package('base', {})
        run(gate.lock, cls.base, True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    @classmethod
    def package(cls, name, changes, lock_from=None):
        root = Path(cls.temp.name) / name
        for path, text in {**FIXTURE, **changes}.items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(text)
        if lock_from:
            shutil.copyfile(lock_from / gate.LOCK, root / gate.LOCK)
        return root

    def test_toolchain_floor(self):
        root = self.package('old', {'lean-toolchain': 'leanprover/lean4:v4.34.1\n'})
        with self.assertRaises(gate.GateError):
            gate.toolchain(root)

    def test_unchanged_head_passes(self):
        head = self.package('same', {}, lock_from=self.base)
        self.assertEqual(run(gate.compare, self.base, head)[0], 0)

    def test_comparator_detects_altered_statement_and_dependency(self):
        # The comparator names the first constant on the path that differs. Changing `double`
        # also changes the definitional height recorded on `Claim`, so both cases stop there.
        for name, changes in [('statement', ALTERED_STATEMENT), ('dependency', ALTERED_DEPENDENCY)]:
            with self.subTest(name):
                head = self.package(name, changes)
                accepted, output = gate.judge(self.base, head, ['Fix.claim'])
                self.assertFalse(accepted)
                self.assertIn("Const does not match between challenge and target 'Fix.Claim'", output)

    def test_stale_lock_fails(self):
        head = self.package('stale', ALTERED_DEPENDENCY, lock_from=self.base)
        self.assertEqual(run(gate.lock, head, False)[0], 1)
        self.assertEqual(run(gate.compare, self.base, head)[0], 1)
        self.assertEqual(run(gate.lock, head, True)[0], 0)
        self.assertEqual(run(gate.lock, head, False)[0], 0)

    def test_declared_revision_passes_with_a_warning(self):
        head = self.package('declared', ALTERED_STATEMENT)
        run(gate.lock, head, True)
        code, output = run(gate.compare, self.base, head)
        self.assertEqual(code, 0, output)
        self.assertIn('title=Statement revision', output)

    def test_declared_revision_still_rejects_extra_axioms(self):
        proofs = FIXTURE['FixProofs.lean'].replace('by unfold Claim double; intro n; omega', 'sorry')
        head = self.package('axiom', {**ALTERED_STATEMENT, 'FixProofs.lean': proofs})
        run(gate.lock, head, True)
        code, output = run(gate.compare, self.base, head)
        self.assertEqual(code, 1, output)
        self.assertIn('sorryAx', output)

    def test_undeclared_difference_fails(self):
        # The statements and their lock are unchanged, but the base's theorem is gone.
        proofs = FIXTURE['FixProofs.lean'].replace('theorem claim', 'theorem claim2')
        coverage = FIXTURE['spec-coverage.json'].replace('Fix.claim', 'Fix.claim2')
        head = self.package('renamed', {'FixProofs.lean': proofs, 'spec-coverage.json': coverage},
                            lock_from=self.base)
        code, output = run(gate.compare, self.base, head)
        self.assertEqual(code, 1, output)
        self.assertIn('title=Statement drift', output)


if __name__ == '__main__':
    unittest.main()
