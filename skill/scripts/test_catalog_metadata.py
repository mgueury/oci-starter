import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('helper', Path(__file__).with_name('catalog_metadata.py'))
h = importlib.util.module_from_spec(spec); spec.loader.exec_module(h)


class GenerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = self.base/'myapp'; self.root.mkdir()
        self.draft = self.base/'draft'; self.draft.mkdir()
        (self.draft/'diagrams').mkdir()
        self.manifest = {**h.DEFAULTS, 'app_name': 'myapp', 'display_name': 'My App',
                         'generated_description': 'Use the application.', 'history_file': 'history.md',
                         'diagrams': [{'kind': 'mermaid', 'caption': 'Flow', 'file': 'diagrams/001.mmd'}]}
        (self.draft/'diagrams/001.mmd').write_text('flowchart LR\n User --> API')
        (self.draft/'architecture.md').write_text('## Technologies\nPython.\n## Architecture Overview\nAPI.\n## Detailed Architecture\nHTTP.')
        self.prepare()

    def prepare(self):
        (self.draft/'metadata.json').write_text(json.dumps(self.manifest))
        (self.draft/'history.md').write_text(h.facts(self.root)['history'])

    def git(self, *args):
        result = subprocess.run(['git', '-C', str(self.root), *args], check=True, capture_output=True,
                                env={**os.environ, 'GIT_AUTHOR_NAME': 'Author', 'GIT_AUTHOR_EMAIL': 'author@example.com',
                                     'GIT_COMMITTER_NAME': 'Committer', 'GIT_COMMITTER_EMAIL': 'committer@example.com'})
        return result.stdout.decode().strip()

    def commit(self, filename, content, message):
        p = self.root/filename; p.parent.mkdir(parents=True, exist_ok=True); p.write_text(content)
        self.git('add', '--', filename); self.git('commit', '-m', message)
        return self.git('rev-parse', 'HEAD')

    def test_new_missing_git_stable_and_incremental(self):
        h.apply(self.root, self.draft)
        before = {str(p.relative_to(self.root)): p.read_bytes() for p in (self.root/'metadata').rglob('*') if p.is_file()}
        self.assertEqual(h.apply(self.root, self.draft)['conflicts'], [])
        self.assertEqual(before, {str(p.relative_to(self.root)): p.read_bytes() for p in (self.root/'metadata').rglob('*') if p.is_file()})
        self.git('init'); first = self.commit('app.py', 'print(1)', 'Add app')
        self.prepare(); h.apply(self.root, self.draft)
        self.assertIn(first, (self.root/'metadata/history.md').read_text())
        second = self.commit('app.py', 'print(2)', 'fix'); self.prepare(); h.apply(self.root, self.draft)
        history = (self.root/'metadata/history.md').read_text()
        self.assertIn(second, history); self.assertIn('lines added', history)
        self.assertIn('Committer: Committer', history)

    def test_manual_edits_and_group_and_unrelated_assets(self):
        h.apply(self.root, self.draft)
        metadata = self.root/'metadata'
        (metadata/'diagrams/001.mmd').write_text('flowchart LR\n Manual --> Diagram')
        (metadata/'notes.txt').write_text('keep')
        m = json.loads((metadata/'metadata.json').read_text()); m['description'] = 'Manual description'; m['tags'] = ['Custom']
        (metadata/'metadata.json').write_text(json.dumps(m))
        original = (metadata/'architecture.md').read_text()
        (self.draft/'architecture.md').write_text(original+'\nNew architecture')
        result = h.apply(self.root, self.draft)
        self.assertEqual(set(result['conflicts']), {'architecture'})
        self.assertEqual((metadata/'architecture.md').read_text(), original)
        self.assertEqual((metadata/'notes.txt').read_text(), 'keep')
        self.assertEqual(json.loads((metadata/'metadata.json').read_text())['tags'], ['Custom'])

    def test_old_export_missing_history_and_first_generation_manual_content(self):
        self.manifest.pop('history_file'); self.prepare()
        # Model an older export with no ownership state or history manifest field.
        shutil = __import__('shutil'); shutil.copytree(self.draft, self.root/'metadata')
        self.manifest['history_file'] = 'history.md'; self.prepare()
        result = h.apply(self.root, self.draft)
        self.assertNotIn('description', result['conflicts'])
        self.assertTrue((self.root/'metadata/.generation.json').exists())
        self.assertIn('unavailable', h.load(self.root/'metadata', 'myapp')[2])

    def test_monorepo_scope_metadata_only_and_uncommitted(self):
        subprocess.run(['git', 'init', str(self.base)], check=True, capture_output=True)
        first = self.commit('app.py', 'print(1)', 'Add app')
        sibling = self.base/'other'; sibling.mkdir(); (sibling/'file').write_text('other')
        self.git('add', str(sibling)); self.git('commit', '-m', 'Sibling only')
        self.commit('metadata/note.md', 'metadata', 'Metadata only')
        (self.root/'app.py').write_text('print(2)')
        result = h.facts(self.root)
        self.assertEqual([c['hash'] for c in result['commits']], [first])
        self.assertEqual(result['uncommitted_files'], ['app.py'])
        self.assertIn('## Uncommitted changes', result['history'])
        self.assertNotIn('Sibling only', result['history'])

    def test_path_symlink_identity_and_size_rejection_before_replace(self):
        h.apply(self.root, self.draft)
        original = (self.root/'metadata/metadata.json').read_bytes()
        for bad in ('../outside', '/etc/passwd'):
            self.manifest['history_file'] = bad; self.prepare()
            with self.assertRaises(ValueError): h.apply(self.root, self.draft)
        self.manifest['history_file'] = 'history.md'; self.prepare()
        (self.draft/'history.md').write_text('x'*1_000_001)
        with self.assertRaises(ValueError): h.apply(self.root, self.draft)
        self.prepare(); (self.draft/'unrelated').symlink_to('/etc/passwd')
        with self.assertRaises(ValueError): h.apply(self.root, self.draft)
        (self.draft/'unrelated').unlink(); (self.root/'terraform.tfvars').write_text('prefix = "different"')
        with self.assertRaisesRegex(ValueError, 'identity conflict'): h.apply(self.root, self.draft)
        self.assertEqual(original, (self.root/'metadata/metadata.json').read_bytes())

    def test_secret_in_commit_summary_is_redacted_from_facts(self):
        self.git('init')
        self.commit('app.py','print(1)','Configure DB_PASSWORD=do-not-log-this-secret')
        result=h.facts(self.root)
        self.assertNotIn('do-not-log-this-secret',json.dumps(result))
        self.assertIn('[redacted]',result['history'])

    def test_generated_overview_refreshes_independently_of_manual_text(self):
        h.apply(self.root,self.draft)
        path=self.root/'metadata/metadata.json'
        m=json.loads(path.read_text());m['description']='Manual overview';path.write_text(json.dumps(m))
        self.manifest['generated_description']='New generated overview';self.prepare()
        h.apply(self.root,self.draft)
        result=json.loads(path.read_text())
        self.assertEqual(result['description'],'Manual overview')
        self.assertEqual(result['generated_description'],'New generated overview')

    def test_architecture_only_preserves_unrelated_content_and_ownership(self):
        h.apply(self.root, self.draft)
        metadata=self.root/'metadata'
        manifest=json.loads((metadata/'metadata.json').read_text())
        manifest['description']='Manual description'
        (metadata/'metadata.json').write_text(json.dumps(manifest))
        before_history=(metadata/'history.md').read_bytes()
        before_state=json.loads((metadata/'.generation.json').read_text())
        self.git('init'); self.commit('new.py','print(1)','A newer application commit')
        self.manifest['generated_description']='Do not replace this field'; self.prepare()
        architecture=(self.draft/'architecture.md').read_text()+'\nUpdated component explanation'
        (self.draft/'architecture.md').write_text(architecture)
        result=h.apply(self.root,self.draft,architecture_only=True)
        self.assertEqual(result['conflicts'],[])
        self.assertEqual((metadata/'history.md').read_bytes(),before_history)
        self.assertEqual((metadata/'architecture.md').read_text(),architecture)
        current=json.loads((metadata/'metadata.json').read_text())
        self.assertEqual(current['description'],'Manual description')
        self.assertEqual(current['generated_description'],manifest['generated_description'])
        state=json.loads((metadata/'.generation.json').read_text())
        for key in ('history','generated_description'):
            self.assertEqual(state['hashes'][key],before_state['hashes'][key])

    def test_architecture_only_preserves_manual_architecture_conflicts(self):
        h.apply(self.root,self.draft)
        diagram=self.root/'metadata/diagrams/001.mmd'
        diagram.write_text('flowchart TB\n Manual --> Component')
        result=h.apply(self.root,self.draft,architecture_only=True)
        self.assertIn('architecture',result['conflicts'])
        self.assertEqual(diagram.read_text(),'flowchart TB\n Manual --> Component')

    def test_architecture_only_requires_existing_metadata(self):
        with self.assertRaisesRegex(ValueError,'existing metadata'):
            h.apply(self.root,self.draft,architecture_only=True)

    def test_missing_git_binary(self):
        with patch.object(h.subprocess, 'run', side_effect=FileNotFoundError):
            self.assertFalse(h.facts(self.root)['git_available'])


if __name__ == '__main__': unittest.main()
