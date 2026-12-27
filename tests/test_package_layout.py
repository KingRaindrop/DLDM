"""Check ZIP names and stage files in isolation without running a downloaded executable."""
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from zipfile import ZipFile

from package_layout import ARCHIVED_SHA, check_layout


ROOT = Path(__file__).resolve().parents[1]
NOTICE = 'LICENSE/THIRD-PARTY-NOTICES.txt'
ARCHIVE = ROOT / 'release' / 'DLDM-0.5.3-Portable-x64.zip'
OLD = ROOT / 'build' / 'qa-053' / 'accept' / 'verified-052' / 'DLDM-0.5.2-Portable-x64.zip'


class PackageLayout(unittest.TestCase):
    def test_signed_baselines(self):
        for version, archive in [('0.5.2', OLD), ('0.5.3', ARCHIVE)]:
            with self.subTest(version=version):
                if not archive.exists():
                    self.skipTest(f'Missing historical fixture {archive.name}')
                digest = sha256(archive.read_bytes()).hexdigest()
                self.assertEqual(digest, ARCHIVED_SHA[version])
                with ZipFile(archive) as source:
                    layout, groups = check_layout(source.namelist(), version, digest)
                self.assertEqual(layout, 1)
                self.assertNotIn(NOTICE, groups)

    @unittest.skipUnless(ARCHIVE.exists(), 'Requires the original signed 0.5.3 fixture')
    def test_fresh_package(self):
        with ZipFile(ARCHIVE) as source:
            old = source.namelist()
        rebuilt = old + [NOTICE]
        layout, groups = check_layout(rebuilt, '0.5.3', 'rebuilt')
        self.assertEqual(layout, 2)
        self.assertEqual(groups[NOTICE], 'payload')
        for names in [old, old + ['extra.txt'], old + [old[0]], old + [NOTICE.lower()], rebuilt + [NOTICE]]:
            with self.assertRaises(ValueError):
                check_layout(names, '0.5.3', 'rebuilt')

    @unittest.skipUnless(ARCHIVE.exists() and shutil.which('pwsh'), 'Requires signed fixture and pwsh')
    def test_staging_preserves_old_layout_and_requires_new_notices(self):
        digest = sha256(ARCHIVE.read_bytes()).hexdigest()
        self.assertEqual(digest, ARCHIVED_SHA['0.5.3'])
        with tempfile.TemporaryDirectory(prefix='dldm-layout-') as folder:
            root = Path(folder)
            with ZipFile(ARCHIVE) as source:
                _, groups = check_layout(source.namelist(), '0.5.3', digest)
                for name, group in groups.items():
                    if group != 'portable':
                        source.extract(name, root / group)

            def stage(target, *args):
                command = ['pwsh', '-NoProfile', '-NonInteractive', '-File', ROOT / 'scripts/Stage-Release.ps1',
                           '-Stage', root / target, '-Bundle', root / 'payload',
                           '-RuntimeSource', root / 'runtime', *args]
                return subprocess.run(command, capture_output=True, timeout=30)

            old = stage('legacy', '-Layout', '1')
            self.assertEqual(old.returncode, 0, old.stderr)
            self.assertFalse((root / 'legacy/payload' / NOTICE).exists())
            self.assertNotEqual(stage('incomplete').returncode, 0)
            shutil.copyfile(ROOT / NOTICE, root / 'payload' / NOTICE)
            new = stage('current')
            self.assertEqual(new.returncode, 0, new.stderr)
            self.assertEqual((root / 'current/payload' / NOTICE).read_bytes(), (ROOT / NOTICE).read_bytes())
            names = ['DLDM.portable']
            for group in ['payload', 'runtime']:
                base = root / 'current' / group
                names.extend(p.relative_to(base).as_posix() for p in base.rglob('*') if p.is_file())
            self.assertEqual(check_layout(names, '0.5.3', 'rebuilt')[0], 2)


if __name__ == '__main__':
    unittest.main()
