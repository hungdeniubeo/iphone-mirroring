import argparse
from contextlib import asynccontextmanager
from types import SimpleNamespace
import hashlib
import pathlib
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
import device_tools as dt
from test_signing import ipa, BUNDLE, TEAM, IDENTITY

SERIAL = 'DEVICE-A'
TARGET = dt.quick_bundle_id(BUNDLE, TEAM)

class LibraryTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup)
        self.root=pathlib.Path(tmp.name)
        self.original=ipa(self.root/'original.ipa')
        self.args=argparse.Namespace(path=str(self.original),bundle=BUNDLE,team=TEAM,allow_reduced=False,remember=True)
        root=patch.object(dt,'library_root',return_value=self.root/'library');root.start();self.addCleanup(root.stop)
        self.install=AsyncMock(return_value=dict(signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+TARGET))
        install=patch.object(dt,'quick_install',self.install);install.start();self.addCleanup(install.stop)
        emit=patch.object(dt,'emit');emit.start();self.addCleanup(emit.stop)

    async def run_install(self):
        await dt.install_and_remember(self.args,SERIAL,None,None,None)

    async def test_original_retained_only_after_success(self):
        await self.run_install()
        record,path=dt.library_entry(SERIAL,TARGET)
        self.assertEqual(path.read_bytes(),self.original.read_bytes())
        self.assertEqual(record['identity'],IDENTITY)
        self.assertEqual(record['sha256'],hashlib.sha256(self.original.read_bytes()).hexdigest())
        self.assertNotEqual(self.install.await_args.args[0].path,str(self.original))
        self.assertIsNone(dt.library_entry('DEVICE-B',TARGET))
        row=dict(bundleID=TARGET,version='1',profileExpiry=1)
        # The original fixture has no explicit version; derive its real metadata.
        row['version']=dt.inspect_ipa(self.original)['version']
        self.assertTrue(dt.annotate_library([row],SERIAL)[0]['renewable'])
        self.assertNotIn('renewable',dt.annotate_library([dict(bundleID=TARGET,version='other',profileExpiry=1)],SERIAL)[0])

    async def test_saved_display_name_and_clone(self):
        self.args.display_name='QA Copy'
        self.args.clone='a'*32
        target=dt.quick_bundle_id(BUNDLE,TEAM,self.args.clone)
        self.install.return_value=dict(signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+target)
        await self.run_install()
        record,path=dt.library_entry(SERIAL,target)
        self.assertEqual(record['displayName'],'QA Copy')
        self.assertEqual(record['clone'],self.args.clone)
        self.assertEqual(path.read_bytes(),self.original.read_bytes())
        self.assertEqual(self.install.await_args.args[0].display_name,'QA Copy')
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))

    async def test_duplicate_saves_custom_name_without_changing_source(self):
        self.args.display_name='Original'
        await self.run_install()
        original_record,original_archive=dt.library_entry(SERIAL,TARGET)
        clone='b'*32
        target=dt.quick_bundle_id(BUNDLE,TEAM,clone)
        self.install.return_value=dict(signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+target)

        @asynccontextmanager
        async def device():
            yield SimpleNamespace(udid=SERIAL,has_developer_mode=False)

        @asynccontextmanager
        async def proxy(**kwargs):
            yield SimpleNamespace(get_apps=AsyncMock(return_value={
                TARGET:{'CFBundleShortVersionString':original_record['version']}
            }))

        args=argparse.Namespace(bundle=TARGET,approve_provisioning=True,display_name='  Bản sao  ')
        with patch.object(dt.uuid,'uuid4',return_value=SimpleNamespace(hex=clone)):
            await dt.duplicate_app(args,SERIAL,None,AsyncMock(return_value=device()),proxy,None)

        record,archive=dt.library_entry(SERIAL,target)
        self.assertEqual(record['displayName'],'Bản sao')
        self.assertEqual(self.install.await_args.args[0].display_name,'Bản sao')
        self.assertEqual(dt.library_entry(SERIAL,TARGET),(original_record,original_archive))
        self.assertEqual(archive.read_bytes(),self.original.read_bytes())
        self.assertEqual(original_archive.read_bytes(),self.original.read_bytes())

    async def test_custom_bundle_and_versions_persist(self):
        custom='com.example.custom';self.args.new_bundle=custom
        self.args.version_override='6.33.1';self.args.build_override='123'
        self.install.return_value=dict(signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+custom,version='6.33.1',buildVersion='123')
        await self.run_install()
        record,path=dt.library_entry(SERIAL,custom)
        self.assertEqual(path.read_bytes(),self.original.read_bytes())
        self.assertEqual(record['customBundle'],custom)
        self.assertEqual(record['version'],'6.33.1')
        self.assertEqual(record['versionOverride'],'6.33.1')
        self.assertEqual(record['buildOverride'],'123')
        self.assertTrue(dt.annotate_library([dict(bundleID=custom,version='6.33.1',profileExpiry=1)],SERIAL)[0]['librarySaved'])
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))

    async def test_failure_leaves_no_record(self):
        self.install.side_effect=dt.DeviceError('rejected')
        with self.assertRaisesRegex(dt.DeviceError,'rejected'):await self.run_install()
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertEqual(list(dt.library_folder(SERIAL,TARGET).glob('*.ipa')),[])

    async def test_replacement_does_not_accumulate_archives(self):
        await self.run_install();before=dt.library_entry(SERIAL,TARGET)[1]
        await self.run_install();after=dt.library_entry(SERIAL,TARGET)[1]
        self.assertNotEqual(before,after);self.assertFalse(before.exists())
        self.assertEqual(len(list(after.parent.glob('*.ipa'))),1)

    async def test_opt_out_replaces_old_library_entry(self):
        await self.run_install();old=dt.library_entry(SERIAL,TARGET)[1]
        self.args.remember=False
        await self.run_install()
        self.assertIsNone(dt.library_entry(SERIAL,TARGET));self.assertFalse(old.exists())

    async def test_rename_keeps_original_and_updates_only_manifest(self):
        await self.run_install()
        record,archive=dt.library_entry(SERIAL,TARGET);before=archive.read_bytes()
        self.args.new_bundle=TARGET;self.args.display_name='Renamed'
        self.install.reset_mock()
        with patch.object(dt,'copy_library_source',wraps=dt.copy_library_source) as snapshot:
            await dt.rename_saved_install(self.args,record,archive,SERIAL,None,None,None)
        snapshot.assert_awaited_once()
        updated,path=dt.library_entry(SERIAL,TARGET)
        self.assertEqual(path,archive);self.assertEqual(path.read_bytes(),before)
        self.assertEqual(updated['displayName'],'Renamed')
        self.assertEqual(updated['sha256'],record['sha256'])
        self.assertEqual(updated['file'],record['file'])
        self.assertEqual(len(list(archive.parent.glob('*.ipa'))),1)
        self.assertFalse(pathlib.Path(self.install.await_args.args[0].path).exists())
        self.assertEqual(list(archive.parent.glob('*.tmp')),[])

    async def test_rename_failure_preserves_manifest_and_archive(self):
        await self.run_install()
        record,archive=dt.library_entry(SERIAL,TARGET);before=archive.read_bytes()
        self.args.new_bundle=TARGET;self.args.display_name='Renamed'
        self.install.side_effect=dt.DeviceError('iOS rejected')
        with self.assertRaisesRegex(dt.DeviceError,'iOS rejected'):
            await dt.rename_saved_install(self.args,record,archive,SERIAL,None,None,None)
        self.assertEqual(dt.library_entry(SERIAL,TARGET),(record,archive))
        self.assertEqual(archive.read_bytes(),before)
        self.assertEqual(list(archive.parent.glob('*.tmp')),[])

    async def test_rename_corrupt_archive_never_installs(self):
        await self.run_install()
        record,archive=dt.library_entry(SERIAL,TARGET)
        archive.write_bytes(b'changed bytes')
        self.args.new_bundle=TARGET;self.args.display_name='Renamed'
        self.install.reset_mock()
        with self.assertRaisesRegex(dt.DeviceError,'Saved IPA changed'):
            await dt.rename_saved_install(self.args,record,archive,SERIAL,None,None,None)
        self.install.assert_not_awaited()
        self.assertEqual(dt.library_entry(SERIAL,TARGET),(record,archive))

    async def test_opt_out_does_not_save(self):
        self.args.remember=False
        await self.run_install()
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertEqual(self.install.await_args.args[0].path,str(self.original))
