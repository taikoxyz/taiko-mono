"""Validate the pinned authorities and the evidence graph through real on-disk mutations."""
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
# The first manifest entry that cites a clause (UNSOURCED entries cite none).
SOURCED = next(e for e in ENTRIES if e['sources'])
PROPERTY = next(e for e in ENTRIES if e['role']=='property' and e['sources'])
# Every pinned file: (config key, error label).
PINS = [(key, label) for key, label, _, _ in coverage.SOURCE_INPUTS]+[('index_source', 'index')]


def fixture(tmp):
    """A scratch repo holding copies of the pinned docs and of formal/etna's evidence files."""
    repo = Path(tmp)
    root = repo/'formal/etna'
    root.mkdir(parents=True)
    shutil.copytree(coverage.REPO/coverage.SPEC_DIR, repo/coverage.SPEC_DIR)
    shutil.copytree(ROOT/'manifests', root/'manifests')
    shutil.copyfile(ROOT/coverage.CONFIG, root/coverage.CONFIG)
    return repo, root


class PinnedSourceTests(unittest.TestCase):
    """A redirected pin or an edit to any pinned file must fail before evidence loads."""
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
        for _, _, path, language in coverage.SOURCE_INPUTS:
            mine = [r for r in rows if r['path'] == path]
            self.assertTrue(mine, path)
            self.assertTrue(all(r['language'] == language and r['id'].startswith(language.upper()+'-') for r in mine))
        self.assertEqual({r['source_commit'] for r in rows}, {coverage.CURRENT_COMMIT})

    def test_every_pinned_file_rejects_edited_bytes(self):
        for key, label in PINS:
            def edit(repo, value):
                path = repo/value[key]['path']
                path.write_bytes(path.read_bytes()+b'\n')
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, label+' digest mismatch'):
                self.check_sources(edit)

    def test_digest_pins_include_marker_bytes(self):
        def drop_marker(repo, value):
            path = repo/coverage.SPEC_PATH
            text = path.read_text()
            self.assertIn('**[MODEL-1-1]** ', text)
            path.write_text(text.replace('**[MODEL-1-1]** ', '', 1))
        with self.assertRaisesRegex(ValueError, 'spec digest mismatch'):
            self.check_sources(drop_marker)

    def test_missing_index_fails_source_validation(self):
        with self.assertRaisesRegex(OSError, 'INDEX.md'):
            self.check_sources(lambda repo, value: (repo/coverage.INDEX_PATH).unlink())

    def test_pin_cannot_redirect_to_identical_bytes(self):
        for key, label in PINS:
            def redirect(repo, value):
                shutil.copyfile(repo/value[key]['path'], repo/'copied.md')
                value[key]['path'] = 'copied.md'
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, f'the {label} source must be'):
                self.check_sources(redirect)

    def test_every_pin_is_required(self):
        for key, label in PINS:
            for broken in (lambda value: value.pop(key), lambda value: value.update({key: []})):
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, label+' reviewed source pin required'):
                    self.check_sources(lambda repo, value: broken(value))

    def test_pin_metadata_is_validated(self):
        for key, _ in PINS:
            for field, bad, diagnostic in [('commit', 'abc', 'full Git commit'),
                                           ('commit', '0'*40, 'identify the #22425 main merge'),
                                           ('revision', 'yesterday', 'ISO revision date'),
                                           ('sha256', 'xyz', 'digest mismatch')]:
                with self.subTest(key=key, field=field, bad=bad), self.assertRaisesRegex(ValueError, diagnostic):
                    self.check_sources(lambda repo, value: value[key].update({field: bad}))


class SpecCoverageTests(unittest.TestCase):
    def check(self,mutate=None):
        """Run the checker on copies: `root` is formal/etna inside a scratch repo holding the docs."""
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

    def test_claim_cannot_reference_unrecorded_source(self):
        self.rejected(self.config(lambda x:x['claims'][0].update(evidence={'CURRENT_EN-missing':[PROPERTY['declaration']]})),
                      'unknown source clause')

    def test_claim_cannot_drop_external_boundaries(self):
        self.rejected(self.config(lambda x:x['claims'][0].update(assumptions=[])),'named boundaries')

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

    def test_only_unsourced_entries_may_cite_no_clause(self):
        self.rejected(self.sourced(lambda e:e.update(sources=[])),
                      'empty or duplicate theorem source list: '+SOURCED['declaration'])

    def test_unsourced_entry_cannot_cite_clauses(self):
        source = SOURCED['sources'][0]
        for name in coverage.UNSOURCED:
            def cite(x):
                entry = next(e for e in x['theorems'] if e['declaration']==name)
                self.assertEqual(entry['sources'],[])
                entry['sources'] = [source]
            with self.subTest(name=name):
                self.rejected(lambda r:self.edit(r,'manifests/design.json',cite),
                              f'{name} is listed in UNSOURCED (backs no clause) but cites {source}')

    def test_spec_bytes_are_pinned(self):
        self.rejected(lambda r:(r.parents[1]/coverage.SPEC_PATH).write_text('changed'),'spec digest mismatch')

    def test_claim_edge_not_in_theorem_map_is_rejected(self):
        # A partial clause and a real property theorem that does not cite it.
        source = PROPERTY['sources'][0]
        other = next(e['declaration'] for e in ENTRIES if e['role']=='property' and source not in e['sources'])
        self.rejected(self.config(lambda x:x['claims'][0].update(evidence={source:[other]})),'claim edge missing')

    def test_claim_cannot_target_deferred_clause(self):
        source = next(r['id'] for r in coverage.inventory() if r['status']=='deferred')
        self.rejected(self.config(lambda x:x['claims'][0].update(evidence={source:[PROPERTY['declaration']]})),
                      'deferred/design-pending')

    def test_claim_cannot_use_unknown_theorem(self):
        def change(x):
            source = next(iter(x['claims'][0]['evidence']))
            x['claims'][0]['evidence'] = {source:['Etna.Design.missing']}
        self.rejected(self.config(change),'unknown theorem')

    def test_used_boundary_cannot_disappear(self):
        self.rejected(self.config(lambda x:x['boundaries'].pop(x['claims'][0]['assumptions'][0])),'named boundaries')

    def test_concrete_only_clause_cannot_support_proof_claim(self):
        # A clause backed only by a regression edge stays deferred and cannot back a claim; a
        # theorem left without sources leaves the graph.
        source = SOURCED['sources'][0]
        name = SOURCED['declaration']
        def mutate(root):
            def edit_manifest(x):
                for e in x['theorems']:
                    e['sources'] = [s for s in e['sources'] if s != source]
                    if e['declaration']==name: e.update(role='regression', sources=[source])
                x['theorems'] = [e for e in x['theorems'] if e['sources'] or e['declaration'] in coverage.UNSOURCED]
            self.edit(root,'manifests/design.json',edit_manifest)
            self.edit(root,coverage.CONFIG,lambda x:x['claims'][0].update(evidence={source:[name]}))
        self.rejected(mutate,'deferred/design-pending')


if __name__ == '__main__':
    unittest.main()
