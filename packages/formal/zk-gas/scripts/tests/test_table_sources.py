"""Check how the table generator selects locked revm sources."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'gen_tables.py'
spec = importlib.util.spec_from_file_location('gen_tables', SCRIPT)
tables = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tables)

CRATES_IO = 'registry+https://github.com/rust-lang/crates.io-index'


class TableSourceTests(unittest.TestCase):
    def test_only_reads_crates_locked_to_crates_io(self):
        with tempfile.TemporaryDirectory() as tmp:
            reth = Path(tmp)
            registry = reth / 'registry'
            packages = {}
            for rel in tables.RETH_FILES.values():
                path = reth / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            for crate, rel in tables.REVM_FILES.values():
                cached = registry / f'{crate}-1.0.0'
                manifest = f'name = "{crate}"\nversion = "1.0.0"\n'
                (cached / rel).parent.mkdir(parents=True, exist_ok=True)
                (cached / rel).write_text(crate)
                (cached / 'Cargo.toml').write_text('[package]\n' + manifest)
                packages[crate] = '[[package]]\n' + manifest

            def write_lock(changed_crate=None, changed_source=None):
                entries = []
                for crate, package in packages.items():
                    source = changed_source if crate == changed_crate else CRATES_IO
                    if source is not None:
                        package += f'source = "{source}"\n'
                    entries.append(package)
                (reth / 'Cargo.lock').write_text(''.join(entries))

            write_lock()
            contents, _ = tables.load(reth, registry)
            for key, (crate, _) in tables.REVM_FILES.items():
                self.assertEqual(contents[key], crate)

            for crate in packages:
                for source in (None, 'git+https://example.org/revm', 'registry+https://example.org/index'):
                    with self.subTest(crate=crate, source=source):
                        write_lock(crate, source)
                        with self.assertRaisesRegex(tables.SourceError, crate):
                            tables.load(reth, registry)
