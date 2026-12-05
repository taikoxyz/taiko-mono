"""Exact reviewed rule edges never inherit a neighboring rule's clause evidence."""
import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('rule_coverage', ROOT/'scripts/rule_coverage.py')
rules = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rules)
coverage = rules.coverage
CONFIG = json.loads((ROOT/coverage.CONFIG).read_text())
ENTRIES = {e['declaration']: e for e in json.loads((ROOT/'manifests/design.json').read_text())['theorems']}
# A reviewed edge whose theorem cites the rule's own clause.
RULE = next(iter(CONFIG['evidence']))


class RuleCoverageTests(unittest.TestCase):
    def rows(self, edit_docs=None, edit_config=None, repin=False):
        """Rule rows over scratch copies of the pinned docs, the manifest and an edited config."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            root = repo/'formal/etna'
            shutil.copytree(coverage.REPO/coverage.SPEC_DIR, repo/coverage.SPEC_DIR)
            shutil.copytree(ROOT/'manifests', root/'manifests')
            if edit_docs:
                edit_docs(repo)
            config = copy.deepcopy(CONFIG)
            if repin:
                for key in ('source', 'index_source'):
                    config[key]['sha256'] = hashlib.sha256((repo/config[key]['path']).read_bytes()).hexdigest()
            if edit_config:
                edit_config(config)
            (root/coverage.CONFIG).write_text(json.dumps(config))
            return rules.rule_rows(root, repo)

    def test_shared_clause_does_not_cover_unlisted_neighbor(self):
        rows = self.rows()
        evidenced = {r['clause'] for r in rows if r['theorems']}
        neighbors = [r for r in rows if r['type'] == 'rule' and r['clause'] in evidenced and r['rule'] not in CONFIG['evidence']]
        self.assertTrue(neighbors, 'no evidenced clause is shared with an unlisted rule')
        for row in neighbors:
            self.assertEqual((row['status'], row['theorems']), ('deferred', []), row['rule'])

    def test_empty_whitelist_defers_all_binding_rules(self):
        rows = [r for r in self.rows(edit_config=lambda c: c.update(evidence={})) if r['type']=='rule']
        self.assertTrue(rows)
        self.assertTrue(all(r['status']=='deferred' and not r['theorems'] for r in rows))

    def test_unsourced_theorem_is_plumbing(self):
        name = next(iter(coverage.UNSOURCED))
        def edit(config):
            config['evidence'][RULE]['theorems'] = [name]
        with self.assertRaisesRegex(ValueError, f'{name} is plumbing'):
            self.rows(edit_config=edit)

    def test_unrelated_theorem_is_rejected(self):
        rows = self.rows()
        name = CONFIG['evidence'][RULE]['theorems'][0]
        other = next(r['rule'] for r in rows if r['type'] == 'rule' and r['clause'] not in ENTRIES[name]['sources'])
        def edit(config):
            config['evidence'][other] = config['evidence'][RULE]
        with self.assertRaisesRegex(ValueError, 'does not cite'):
            self.rows(edit_config=edit)

    def test_supporting_guard_is_visible_without_becoming_partial(self):
        rows = [r for r in self.rows() if r['status'] == 'supporting']
        self.assertTrue(rows)
        for row in rows:
            self.assertTrue(row['theorems'])
            self.assertTrue(all(ENTRIES[n]['role'] == 'supporting' for n in row['theorems']), row['rule'])

    def test_unknown_theorem_is_rejected(self):
        def edit(config):
            config['evidence'][RULE]['theorems'] = ['Etna.Design.not_a_theorem']
        with self.assertRaisesRegex(ValueError, 'unknown theorem'):
            self.rows(edit_config=edit)

    def test_unknown_rule_is_rejected(self):
        def edit(config):
            config['evidence']['LAND-6.1-99'] = config['evidence'][RULE]
        with self.assertRaisesRegex(ValueError, 'unknown rule'):
            self.rows(edit_config=edit)

    def test_review_reason_required(self):
        def edit(config):
            config['evidence'][RULE]['reason'] = ' '
        with self.assertRaisesRegex(ValueError, 'needs a reason'):
            self.rows(edit_config=edit)

    def test_duplicate_evidence_is_rejected(self):
        def edit(config):
            edge = config['evidence'][RULE]['theorems']
            edge += edge
        with self.assertRaisesRegex(ValueError, 'duplicate theorem'):
            self.rows(edit_config=edit)

    def test_index_edit_is_rejected(self):
        def edit(repo):
            path = repo/rules.INDEX_PATH
            path.write_text(path.read_text().replace('Proof completeness','Proof soundness',1))
        with self.assertRaisesRegex(ValueError, 'index digest mismatch'):
            self.rows(edit_docs=edit)

    def test_marker_only_edit_is_rejected(self):
        def edit(repo):
            path = repo/rules.SPEC_PATH
            path.write_text(path.read_text().replace('**[FI-7.2-1]**','**[FI-7.2-1a]**',1))
        with self.assertRaisesRegex(ValueError, 'spec digest mismatch'):
            self.rows(edit_docs=edit)

    def test_markers_must_match_index(self):
        def edit(repo):
            path = repo/rules.INDEX_PATH
            text = path.read_text()
            row = next(line for line in text.splitlines() if line.startswith('| FI-7.2-1 '))
            path.write_text(text.replace(row+'\n','',1))
        with self.assertRaisesRegex(ValueError, 'markers and INDEX rows differ'):
            self.rows(edit_docs=edit, repin=True)

    def test_committed_report_is_fresh(self):
        self.assertEqual((ROOT/rules.REPORT).read_text(), rules.render(rules.rule_rows()))

    def test_every_index_id_is_recorded_once(self):
        rows = self.rows()
        index = rules.index_rows((coverage.REPO/rules.INDEX_PATH).read_text())
        self.assertEqual(len(rows), len(index))
        self.assertEqual({r['rule']: r['type'] for r in rows}, {rule: row['type'] for rule, row in index.items()})
        retired = [r for r in rows if r['type'] == 'retired']
        self.assertTrue(retired)
        self.assertTrue(all(r['status'] == 'retired' and r['clause'] is None and not r['theorems'] for r in retired))


if __name__ == '__main__':
    unittest.main()
