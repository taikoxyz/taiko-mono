"""Validate the pinned authorities, the evidence graph and the headline claims through real
on-disk mutations."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import importlib.util

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('coverage',ROOT/'scripts/check_spec_coverage.py')
coverage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(coverage)


ENTRIES = json.loads((ROOT/'manifests/design.json').read_text())['theorems']
SOURCED = ENTRIES[0]
PROPERTY = next(e for e in ENTRIES if e['role']=='property' and e['sources'])
CLAIM = next(iter(json.loads((ROOT/coverage.CONFIG).read_text())['claims']))


def fixture(tmp):
    """A scratch repo holding copies of the pinned docs and of packages/formal/etna's evidence files."""
    repo = Path(tmp)
    root = repo/'packages/formal/etna'
    root.mkdir(parents=True)
    shutil.copytree(coverage.REPO/coverage.SPEC_DIR, repo/coverage.SPEC_DIR)
    shutil.copytree(ROOT/'manifests', root/'manifests')
    shutil.copyfile(ROOT/coverage.CONFIG, root/coverage.CONFIG)
    return repo, root


class PinnedSourceTests(unittest.TestCase):
    """A missing or extra pin or an edit to any pinned file must fail before evidence loads."""
    def check_sources(self, mutate=None):
        with tempfile.TemporaryDirectory() as tmp:
            repo, root = fixture(tmp)
            value = json.loads((root/coverage.CONFIG).read_text())
            if mutate:
                mutate(repo, value)
            (root/coverage.CONFIG).write_text(json.dumps(value))
            return coverage.source_rows(root, repo)

    def test_every_authority_has_its_own_inventory(self):
        rows = self.check_sources()
        for path, language in coverage.AUTHORITIES.items():
            mine = [r for r in rows if r['path'] == path]
            self.assertTrue(mine, path)
            self.assertTrue(all(r['language'] == language and r['id'].startswith(language.upper()+'-') for r in mine))

    def test_every_pinned_file_rejects_edited_bytes(self):
        for pinned in coverage.PINNED:
            def edit(repo, value):
                path = repo/pinned
                path.write_bytes(path.read_bytes()+b'\n')
            with self.subTest(path=pinned), self.assertRaisesRegex(ValueError, 'digest mismatch: '+pinned):
                self.check_sources(edit)

    def test_digest_pins_include_marker_bytes(self):
        def drop_marker(repo, value):
            path = repo/coverage.SPEC_PATH
            text = path.read_text()
            self.assertIn('**[MODEL-1-1]** ', text)
            path.write_text(text.replace('**[MODEL-1-1]** ', '', 1))
        with self.assertRaisesRegex(ValueError, 'digest mismatch: '+coverage.SPEC_PATH):
            self.check_sources(drop_marker)

    def test_missing_index_fails_source_validation(self):
        with self.assertRaisesRegex(OSError, 'INDEX.md'):
            self.check_sources(lambda repo, value: (repo/coverage.INDEX_PATH).unlink())

    def test_the_pinned_paths_are_fixed(self):
        for path in coverage.PINNED:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'sources must pin exactly'):
                self.check_sources(lambda repo, value: value['sources'].pop(path))
        with self.assertRaisesRegex(ValueError, 'sources must pin exactly'):
            self.check_sources(lambda repo, value: value['sources'].update({'copied.md': '0'*64}))

    def test_reviewed_commit_is_required(self):
        for bad in ('abc', ''):
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, 'full Git commit'):
                self.check_sources(lambda repo, value: value.update(commit=bad))


class SpecCoverageTests(unittest.TestCase):
    def check(self,mutate=None):
        """Run the checker on copies: `root` is packages/formal/etna inside a scratch repo holding the docs."""
        with tempfile.TemporaryDirectory() as tmp:
            repo, root = fixture(tmp)
            if mutate: mutate(root)
            return subprocess.run([sys.executable,str(ROOT/'scripts/check_spec_coverage.py'),'--root',str(root),
                                   '--repo',str(repo)],
                                  capture_output=True,text=True)

    def edit(self,root,name,change):
        file = root/name
        value = json.loads(file.read_text())
        change(value)
        file.write_text(json.dumps(value))

    def config(self, change):
        return lambda r:self.edit(r,coverage.CONFIG,change)

    def rejected(self,mutate,diagnostic):
        result = self.check(mutate)
        self.assertNotEqual(result.returncode,0)
        self.assertIn(diagnostic,result.stderr)

    def test_current_inventory_passes(self):
        result = self.check()
        self.assertEqual(result.returncode,0,result.stderr)

    def test_claim_cannot_drop_external_boundaries(self):
        self.rejected(self.config(lambda x:x['claims'][CLAIM].update(assumptions=[])),'named boundaries')

    def test_duplicate_theorem_rejected(self):
        self.rejected(lambda r:self.edit(r,'manifests/design.json',lambda x:x['theorems'].append(x['theorems'][0])),'duplicate theorem')

    def test_unknown_role_rejected(self):
        self.rejected(lambda r:self.edit(r,'manifests/design.json',lambda x:x['theorems'][0].update(role='full-coverage')),'theorem role')

    def sourced(self, change):
        """Apply `change` to the manifest entry SOURCED."""
        def edit(x):
            change(next(e for e in x['theorems'] if e['declaration']==SOURCED['declaration']))
        return lambda r:self.edit(r,'manifests/design.json',edit)

    def test_unknown_source_rejected(self):
        self.rejected(self.sourced(lambda e:e.update(sources=['CURRENT_EN-missing'])),'theorem source')

    def test_every_entry_cites_a_clause(self):
        self.rejected(self.sourced(lambda e:e.update(sources=[])),
                      'empty or duplicate theorem source list: '+SOURCED['declaration'])

    def test_spec_bytes_are_pinned(self):
        self.rejected(lambda r:(r.parents[2]/coverage.SPEC_PATH).write_text('changed'),'digest mismatch: '+coverage.SPEC_PATH)

    def test_claim_must_link_the_theorem_that_states_it(self):
        self.rejected(self.config(lambda x:x['claims'][CLAIM].update(theorem='Etna.Design.missing')),'must link')

    def test_every_headline_statement_needs_a_claim(self):
        self.rejected(self.config(lambda x:x['claims'].pop(CLAIM)),'claims must name exactly')

    def test_claim_needs_a_general_property(self):
        def demote(x):
            next(e for e in x['theorems'] if e['type']=='Statements.'+CLAIM).update(role='supporting')
        self.rejected(lambda r:self.edit(r,'manifests/design.json',demote),'requires a general property theorem')

    def test_used_boundary_cannot_disappear(self):
        self.rejected(self.config(lambda x:x['boundaries'].pop(x['claims'][CLAIM]['assumptions'][0])),'named boundaries')

    def test_regression_edge_leaves_its_clause_deferred(self):
        source = SOURCED['sources'][0]
        with tempfile.TemporaryDirectory() as tmp:
            repo, root = fixture(tmp)
            def edit_manifest(x):
                for e in x['theorems']:
                    if source in e['sources']: e.update(role='regression')
            self.edit(root,'manifests/design.json',edit_manifest)
            self.edit(root,coverage.CONFIG,lambda x:x.update(claims={}))
            def drop_headlines(x):
                x['theorems'] = [e for e in x['theorems'] if not e['type'].startswith('Statements.')]
            self.edit(root,'manifests/design.json',drop_headlines)
            row = next(r for r in coverage.inventory(root,repo) if r['id']==source)
        self.assertTrue(row['theorems'])
        self.assertEqual(row['status'],'deferred')


if __name__ == '__main__':
    unittest.main()
