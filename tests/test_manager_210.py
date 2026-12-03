import io
import json
import pathlib
import tempfile
import unittest
import zipfile
import hashlib
from unittest.mock import AsyncMock,patch
import device_tools as dt
import bridge

class ManagerTests(unittest.TestCase):
    def test_clone_is_distinct_and_stable(self):
        original=dt.quick_bundle_id('com.example.app','TESTTEAM01')
        clone=dt.quick_bundle_id('com.example.app','TESTTEAM01','a'*32)
        self.assertNotEqual(original,clone)
        self.assertEqual(clone,dt.quick_bundle_id('com.example.app','TESTTEAM01','a'*32))
        self.assertNotEqual(clone,dt.quick_bundle_id('com.example.app','TESTTEAM01','b'*32))
        with self.assertRaises(dt.DeviceError):dt.quick_bundle_id('com.example.app','TESTTEAM01','../x')

    def fixture(self,path='folder/test.txt',device='phone'):
        stream=io.BytesIO()
        with zipfile.ZipFile(stream,'w') as archive:
            payload=b'test'
            manifest=dict(schema=1,device=device,bundle='com.example.app',version='1',entries=[
                dict(path='folder',directory=True),
                dict(path=path,directory=False,size=4,sha256=hashlib.sha256(payload).hexdigest(),member='files/1')])
            archive.writestr('manifest.json',json.dumps(manifest))
            archive.writestr('files/1',payload)
        stream.seek(0)
        return stream

    def test_backup_manifest(self):
        with zipfile.ZipFile(self.fixture()) as archive:
            self.assertEqual(len(dt.validate_backup(archive,'phone','com.example.app','1')),2)
        for path,device in [('../bad','phone'),('/root','phone'),('folder/test.txt','other')]:
            with zipfile.ZipFile(self.fixture(path,device)) as archive,self.assertRaises(dt.DeviceError):
                dt.validate_backup(archive,'phone','com.example.app','1')

    def test_process_metrics(self):
        rows=[dict(pid=1,name='test',cpuUsage=9.5,physFootprint=1234),dict(pid=2,name='bad',cpuUsage=float('nan'),physFootprint=-1),dict(pid=3,name='idle',cpuUsage=0,physFootprint=1)]
        self.assertEqual([x['pid'] for x in bridge.process_metrics(rows)],[1,3])
        self.assertEqual(bridge.process_metrics(rows)[0]['memory'],1234)

class BackupTests(unittest.IsolatedAsyncioTestCase):
    async def test_backup_paths(self):
        fake=AsyncMock()
        fake.listdir.side_effect=[['file']]
        fake.stat.side_effect=[{'st_ifmt':'S_IFDIR'},{'st_ifmt':'S_IFDIR'},{'st_ifmt':'S_IFREG','st_size':4}]
        self.assertEqual(await dt.document_tree(fake),[dict(path='file',directory=False,size=4)])

    async def test_restore_collision_no_write(self):
        fake=AsyncMock()
        fake.stat.return_value={'st_ifmt':'S_IFDIR'}
        fake.exists.return_value=True
        with tempfile.TemporaryDirectory() as directory:
            p=pathlib.Path(directory)/'backup.zip'
            p.write_bytes(ManagerTests().fixture().getvalue())
            with self.assertRaisesRegex(dt.DeviceError,'overwrite'):
                await dt.restore_documents_backup(fake,p,'phone','com.example.app','1')
        fake.fopen.assert_not_awaited()
        fake.makedirs.assert_not_awaited()
