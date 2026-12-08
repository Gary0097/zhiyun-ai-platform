import hashlib
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import zipfile

spec = importlib.util.spec_from_file_location('transaction', Path(__file__).with_name('runtime-transaction.py'))
tx = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tx)


class RuntimeTransaction(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.runtime = self.root / 'apps/zhizaoyunAIOS/runtime'
        for role in ('qwenpaw-hub', 'zhizaoyunAIOS'):
            v = self.runtime / role / 'venv'
            v.mkdir(parents=True)
            (v / 'version').write_text('old')
        self.data = self.runtime.parent / 'workspace' / 'contract'
        self.data.parent.mkdir()
        self.data.write_text('customer')
        self.archive = self.root / 'component.zip'
        with zipfile.ZipFile(self.archive,'w') as out:
            out.writestr('wheels/qwenpaw-2.3.0.post1-py3-none-any.whl', 'fixture')
        self.receipt = dict(version='2.3.0.post1', sha256=hashlib.sha256(self.archive.read_bytes()).hexdigest(),size=self.archive.stat().st_size)

    def provision(self, root, runtime, out, receipt):
        for role in ('qwenpaw-hub', 'zhizaoyunAIOS'):
            v = runtime / role / 'venv'
            v.mkdir()
            (v / 'version').write_text('new')

    def test_commit_preserves_customer_and_exact_backup(self):
        where = tx.install(self.root, self.archive, self.receipt, self.provision)
        self.assertEqual((where/'data-snapshot/apps/zhizaoyunAIOS/workspace/contract').read_text(),'customer')
        self.assertEqual((where/'previous/1/version').read_text(),'old')
        self.assertEqual(self.data.read_text(),'customer')
        self.assertEqual(json.loads((self.runtime/'active-runtime.json').read_text()),self.receipt)
        self.assertFalse((self.runtime/tx.PENDING).exists())

    def test_health_failure_restores_both_roles_and_receipts(self):
        receipt = self.runtime/'active-runtime.json'
        receipt.write_text('old receipt')
        marker = self.runtime/'qwenpaw-hub/hub-office.ok'
        marker.write_text('old marker')
        def broken(*args):
            self.provision(*args)
            marker.write_text('new marker')
            raise RuntimeError('office smoke failed')
        with self.assertRaisesRegex(RuntimeError,'office smoke failed'):
            tx.install(self.root,self.archive,self.receipt,broken)
        for role in ('qwenpaw-hub','zhizaoyunAIOS'):
            self.assertEqual((self.runtime/role/'venv/version').read_text(),'old')
        self.assertEqual(receipt.read_text(),'old receipt')
        self.assertEqual(marker.read_text(),'old marker')
        self.assertFalse((self.runtime/'runtime-wheels').exists())
        self.assertFalse((self.runtime/tx.PENDING).exists())

    def test_interrupted_partial_move_is_recoverable_once(self):
        name='runtime-tx-'+'1'*32
        work=tx.transaction_path(self.root,name)
        (work/'previous').mkdir(parents=True)
        (work/'quarantine').mkdir()
        old=[(self.runtime/item).exists() for item in tx.MANAGED]
        tx.atomic_json(work/'plan.json',{'existed':old})
        tx.atomic_json(self.runtime/tx.PENDING,{'transaction':name})
        first=self.runtime/tx.MANAGED[1]
        first.rename(work/'previous/1')
        first.mkdir()
        self.assertTrue(tx.recover(self.root))
        self.assertEqual((first/'version').read_text(),'old')
        self.assertFalse(tx.recover(self.root))

    def test_bad_archive_rejected_before_changing_install(self):
        with zipfile.ZipFile(self.archive,'w') as z:
            z.writestr('etc/unknown.txt','non wheel')
        self.receipt.update(sha256=hashlib.sha256(self.archive.read_bytes()).hexdigest(),size=self.archive.stat().st_size)
        with self.assertRaises(ValueError):
            tx.install(self.root,self.archive,self.receipt,self.provision)
        self.assertFalse((self.runtime/tx.PENDING).exists())
        self.assertEqual((self.runtime/'qwenpaw-hub/venv/version').read_text(),'old')


if __name__ == '__main__':
    unittest.main()
