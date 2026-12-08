"""Distribution checks for the bundled runtime, traditional EXE and component ZIP."""
import hashlib
import io
import json
import runpy
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path
from zipfile import ZipFile

api = runpy.run_path(str(Path(__file__).with_name('office-distribution.py')))
audit = api['audit']
build_wheel = api['build_wheel']
digest = api['file_hash']
dist_info = 'qwenpaw-2.3.0.post1.dist-info'
filename = 'qwenpaw-2.3.0.post1-py3-none-any.whl'


def zipped(files):
    out = io.BytesIO()
    with ZipFile(out, 'w') as archive:
        for path, content in files.items():
            archive.writestr(path, content)
    return out.getvalue()


class OfficeDistributionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.upstream = self.root / filename
        files = {
            f'{dist_info}/METADATA': 'Metadata-Version: 2.1\nName: qwenpaw\nVersion: 2.3.0.post1\nProvides-Extra: hub\n',
            f'{dist_info}/WHEEL': 'Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n',
            f'{dist_info}/licenses/LICENSE': 'Upstream runtime license',
            f'{dist_info}/RECORD': '',
            f'{dist_info}/RECORD.jws': 'signature on the upstream record',
            'qwenpaw/__init__.py': 'x = 42\n',
            'qwenpaw/agents/skills/file_reader-zh/SKILL.md': 'file reader',
        }
        for skill in api['EXCLUDED']:
            files[f'qwenpaw/agents/skills/{skill}/example.txt'] = 'synthetic fixture'
        self.upstream.write_bytes(zipped(files))
        self.clean = self.root / 'wheelhouse' / filename

    def clean_wheel(self):
        return build_wheel(self.upstream, self.clean.parent, digest(self.upstream))

    def test_provenance_reproducibility_and_retained_bytes(self):
        receipt = self.clean_wheel()
        first_output = self.clean.read_bytes()
        self.assertEqual(self.clean_wheel(), receipt)
        self.assertEqual(self.clean.read_bytes(), first_output)
        self.assertEqual(receipt['distributed_sha256'], digest(self.clean))
        self.assertEqual(set(receipt['removed_skill_trees']), api['EXCLUDED'])
        with ZipFile(self.clean) as clean, ZipFile(self.upstream) as source:
            for name in clean.namelist():
                if '/licenses/rapidocr/' not in name and name not in (f'{dist_info}/RECORD', f'{dist_info}/{api["RECEIPT"]}'):
                    self.assertEqual(clean.read(name), source.read(name))
            self.assertIn(f'{dist_info}/licenses/LICENSE', clean.namelist())
            self.assertNotIn(f'{dist_info}/RECORD.jws', clean.namelist())
        self.assertEqual(audit(self.clean), 1)
        with self.assertRaisesRegex(ValueError, 'RapidOCR wheel'):
            audit(self.clean, require_ocr=True)

    def test_bad_digest_does_not_replace_finished_wheel(self):
        self.clean_wheel()
        before = digest(self.clean)
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            build_wheel(self.upstream, self.clean.parent, '0' * 64)
        self.assertEqual(digest(self.clean), before)

    def test_nested_original_in_exe_and_cache_are_refused(self):
        self.clean_wheel()
        component = {'wheelhouse/' + filename: self.clean.read_bytes()}
        exe = self.root / 'setup.exe'
        exe.write_bytes(b'MZtest prefix ZYLZWC1!' + zipped({'component.zip': zipped(component)}))
        self.assertEqual(audit(exe), 1)
        component['cache/spare/' + filename] = self.upstream.read_bytes()
        exe.write_bytes(b'MZtest prefix ZYLZWC1!' + zipped({'component.zip': zipped(component)}))
        with self.assertRaises((ValueError, KeyError)):
            audit(exe)
        extra = self.root / 'stage' / 'apps/zhizaoyunAIOS/runtime/cache/uv/simple-v17/index'
        extra.parent.mkdir(parents=True)
        extra.write_text('cache data')
        with self.assertRaisesRegex(ValueError, 'uv cache'):
            audit(self.root / 'stage')

    def test_reviewed_ocr_wheel_still_checks_the_actual_model(self):
        filename = 'rapidocr_onnxruntime-1.4.4-py3-none-any.whl'
        wheel = self.root / filename
        wheel.write_bytes(zipped({
            'rapidocr_onnxruntime-1.4.4.dist-info/METADATA': (
                'Name: rapidocr-onnxruntime\nVersion: 1.4.4\nLicense: Apache-2.0\n'),
            'rapidocr_onnxruntime/config.yaml': b'local config',
            'rapidocr_onnxruntime/models/det.onnx': b'wrong local weights',
        }))
        lock = {'distribution': 'rapidocr-onnxruntime', 'version': '1.4.4', 'codeLicense': 'Apache-2.0',
                'wheelSha256': digest(wheel), 'configSha256': hashlib.sha256(b'local config').hexdigest(),
                'models': {'det.onnx': hashlib.sha256(b'reviewed local weights').hexdigest()}}
        (self.root / 'MODELS.json').write_text(json.dumps(lock))
        with patch.dict(api['verify_ocr_wheel'].__globals__, {'OCR_NOTICE_DIR': self.root}):
            with self.assertRaisesRegex(ValueError, 'model/config digest mismatch'):
                audit(wheel, require_ocr=True)

    def test_rejects_tampered_record_and_restricted_unpacked_content(self):
        self.clean_wheel()
        with ZipFile(self.clean) as good:
            contents = {item: good.read(item) for item in good.namelist()}
        contents['qwenpaw/__init__.py'] = b'changed'
        self.clean.write_bytes(zipped(contents))
        with self.assertRaisesRegex(ValueError, 'RECORD check'):
            audit(self.clean)
        unpacked = self.root / 'loose' / 'wheelhouse/QwenPaw/agents/skills/Pdf-EN/SKILL.md'
        unpacked.parent.mkdir(parents=True)
        unpacked.write_text('fixture')
        with self.assertRaisesRegex(ValueError, 'Excluded upstream'):
            audit(self.root / 'loose')


if __name__ == '__main__':
    unittest.main()
