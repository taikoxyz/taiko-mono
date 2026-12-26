"""check.py accepts the package and rejects the edits it exists to catch."""
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check  # noqa: E402


class CheckTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.root = self.repo/'packages/formal/etna'
        shutil.copytree(check.ROOT, self.root, ignore=shutil.ignore_patterns('.lake', '__pycache__'))
        for path in check.SOURCES:
            (self.repo/path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(check.REPO/path, self.repo/path)

    def assert_rejected(self, message):
        errors = check.check(self.root, self.repo)
        self.assertTrue(any(message in error for error in errors), errors)

    def append(self, path, text):
        with (self.root/path).open('a') as file:
            file.write('\n' + text + '\n')

    def configure(self, change):
        path = self.root/'spec-coverage.json'
        config = json.loads(path.read_text())
        change(config)
        path.write_text(json.dumps(config))

    def test_the_package_passes(self):
        self.assertEqual(check.check(self.root, self.repo), [])

    def test_words_that_run_code_or_skip_proofs(self):
        for text in ['theorem t : False := sorry', 'theorem t : 1 = 1 := by native_decide', 'axiom a : False',
                     'local notation "x" => 1', 'macro "m" : term => `(1)', '#eval 1', 'open Lean Elab',
                     'set_option debug.skipKernelTC true', '@[implemented_by f] def g := 1']:
            with self.subTest(text):
                self.assertTrue(check.source_errors('EtnaProofs.X', check.tokens(text)))

    def test_words_in_comments_strings_and_names(self):
        text = '/- sorry /- axiom -/ macro -/\ndef prefixes := ("sorry", \'"\', x\'.syntaxes) -- #eval'
        self.assertEqual(check.source_errors('EtnaProofs.X', check.tokens(text)), [])
        for text in ['/- open', 'def x := "open', '«sorry»']:
            with self.subTest(text), self.assertRaises(ValueError):
                check.tokens(text)

    def test_library_layers(self):
        self.append('EtnaModel/Common.lean', 'theorem t : True := trivial')
        self.assert_rejected('EtnaModel holds definitions')
        self.append('EtnaStatements/Funds.lean', 'import EtnaProofs.Funds')
        self.assert_rejected('EtnaStatements.Funds: forbidden import EtnaProofs.Funds')
        (self.root/'EtnaProofs/Loose.lean').write_text('def loose := 1\n')
        self.assert_rejected('EtnaProofs.Loose: not imported')
        (self.root/'Other.lean').write_text('def other := 1\n')
        self.assert_rejected('Other: not in a library')

    def test_build_settings(self):
        self.append('lakefile.toml', '[leanOptions]\ndebug.skipKernelTC = true')
        self.assert_rejected('lakefile.toml')

    def test_every_specification_byte_is_pinned(self):
        for path in check.SOURCES:
            with self.subTest(path):
                original = (self.repo/path).read_bytes()
                (self.repo/path).write_bytes(original + b'\n')
                self.assert_rejected(path)
                (self.repo/path).write_bytes(original)

    def test_evidence(self):
        rules = check.rules(self.root, self.repo)
        limit = next(rule for rule, row in rules.items() if row['type'] == 'limitation')
        edge = json.loads((self.root/'spec-coverage.json').read_text())['evidence']['LAND-6.1-2']
        for rule, change in [('LAND-6.1-9999', {}), (limit, {}), ('LAND-6.1-2', {'theorems': []}),
                             ('LAND-6.1-2', {'reason': ' '}), ('LAND-6.1-2', {'status': 'proved'})]:
            with self.subTest(rule, **change):
                self.configure(lambda config: config['evidence'].update({rule: edge | change}))
                self.assert_rejected(f'evidence for {rule}')
                shutil.copyfile(check.ROOT/'spec-coverage.json', self.root/'spec-coverage.json')

    def test_claims_name_their_assumptions(self):
        self.configure(lambda config: config['boundaries'].pop('settlement_committee'))
        self.assert_rejected('claim LandedCheckpointsSigned')


if __name__ == '__main__':
    unittest.main()
