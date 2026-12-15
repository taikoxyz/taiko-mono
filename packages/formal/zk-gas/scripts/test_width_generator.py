"""Exercise the built Lean width exporter: reproducible output, drift, missing files, arguments."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / '.lake/build/bin/generate-width-vectors'
CORPUS = ROOT.parents[2] / 'testdata/zk_gas_vectors'
WIDTH = CORPUS / 'guest-width-vectors.json'
BUILDS = ['usize64', 'usize32', 'alethia32']


class WidthGeneratorTests(unittest.TestCase):
    def run_generator(self, *args):
        return subprocess.run([str(BINARY), *map(str, args)], capture_output=True, text=True)

    def test_export_and_check_are_reproducible(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'width.json'
            result = self.run_generator(CORPUS, path)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(path.read_bytes(), WIDTH.read_bytes())
            result = self.run_generator('--check', CORPUS, path)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_check_rejects_missing_or_changed_expectations(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'width.json'
            result = self.run_generator('--check', CORPUS, path)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertFalse(path.exists())
            changed = WIDTH.read_text().replace('"halt_keep"', '"halt_spend_all"', 1)
            self.assertNotEqual(changed, WIDTH.read_text())
            path.write_text(changed)
            result = self.run_generator('--check', CORPUS, path)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(path.read_text(), changed)

    def test_rejects_a_trace_the_model_does_not_reproduce(self):
        # One recorded gas_after changed: the export fails instead of writing what the model says.
        with tempfile.TemporaryDirectory() as temp:
            corpus = Path(temp) / 'corpus'
            shutil.copytree(CORPUS / 'traces', corpus / 'traces')
            trace = corpus / 'traces/keccak.keccak256.offset_above_u64_word_oog.jsonl'
            lines = trace.read_text().splitlines()
            index = next(i for i, line in enumerate(lines) if '"gas_after"' in line)
            event = json.loads(lines[index])
            event['gas_after'] = hex(int(event['gas_after'], 16) + 1)
            lines[index] = json.dumps(event, separators=(',', ':'))
            trace.write_text('\n'.join(lines) + '\n')
            result = self.run_generator(corpus, Path(temp) / 'width.json')
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn('usize64 gives gas_after', result.stderr)

    def test_bad_arguments_fail(self):
        for args in [[], ['a'], ['--check', 'a'], ['--check', 'a', 'b', 'c'], ['--x', 'b']]:
            result = self.run_generator(*args)
            self.assertEqual(result.returncode, 2, result.stderr)

    def test_rows(self):
        data = json.loads(WIDTH.read_text())
        self.assertEqual(list(data), ['schema_version', 'schedule', 'rows'])
        self.assertEqual(data['schema_version'], 1)
        self.assertEqual(data['schedule'], 'unzen')
        rows = data['rows']
        self.assertEqual(len(rows), 13)
        keys = [(r['vector'], r['event']) for r in rows]
        self.assertEqual(keys, sorted(keys))
        self.assertEqual(len(set(keys)), len(keys))
        for row in rows:
            with self.subTest(vector=row['vector'], event=row['event']):
                self.assertEqual(list(row), ['vector', 'event', 'op', 'gas', 'stack', *BUILDS])
                self.assertTrue((CORPUS / 'traces' / f"{row['vector']}.jsonl").is_file())
                for build in BUILDS:
                    self.assertEqual(list(row[build]), ['gas_after', 'zk', 'outcome', 'branch'])
                self.assertEqual(row['alethia32'], row['usize64'])
                self.assertNotEqual(row['usize32']['gas_after'], row['usize64']['gas_after'])
                self.assertEqual(row['usize64']['outcome'], 'halt_spend_all')
                self.assertEqual(row['usize32']['outcome'], 'halt_keep')
                self.assertIn(row['op'], [0x20, 0xa0, 0xa1, 0xa2, 0xa3])
                length = int(row['stack'][1], 16)
                self.assertTrue(2**32 <= length < 2**64, row['stack'])


if __name__ == '__main__':
    unittest.main()
