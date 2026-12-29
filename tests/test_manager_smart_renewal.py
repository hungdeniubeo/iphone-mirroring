"""App Manager Smart Renew starts with an installation and never needs an IPA for diagnosis."""
import argparse
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import plistlib
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock,patch
import zipfile

import device_tools as dt
from test_signing import BUNDLE,TEAM,IDENTITY,profile,macho
from test_extension_selection import extension

SERIAL='DEVICE-A'
TARGET=BUNDLE+'.'+TEAM
APP_ID=TEAM+'.'+TARGET
KEYS=f'  1) {IDENTITY} "Apple Development: Test"'
SIGNER=dict(id=TEAM,identity=IDENTITY)
ALTERNATE=dict(id=TEAM,identity='B'*40)


class ManagerSmartRenewalTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        self.root=Path(temp.name)
        self.downloads=self.root/'Downloads';self.downloads.mkdir()
        self.enterContext(patch.object(Path,'home',return_value=self.root))
        self.meta=dict(CFBundleIdentifier=TARGET,CFBundleShortVersionString='1.2',CFBundleVersion='23',
                       CFBundleDisplayName='Demo',ApplicationIdentifier=APP_ID,TeamIdentifier=TEAM,
                       SignerIdentity=IDENTITY,Entitlements={'application-identifier':APP_ID,
                       'com.apple.developer.team-identifier':TEAM,'get-task-allow':True,
                       'keychain-access-groups':[APP_ID]})
        self.old=profile(ExpirationDate=datetime.now(timezone.utc)+timedelta(days=1),
                         UUID='00000000-0000-0000-0000-000000000001')
        self.old['Entitlements']['application-identifier']=APP_ID
        self.profiles=[self.old];self.ids='';self.teams=[ALTERNATE]
        self.args=argparse.Namespace(bundle=TARGET,app_version='1.2',source_build=None,path=None)
        self.devices=AsyncMock(return_value=[SimpleNamespace(serial=SERIAL,is_usb=True)])
        @asynccontextmanager
        async def lock():
            yield SimpleNamespace(udid=SERIAL,has_developer_mode=False)
        @asynccontextmanager
        async def proxy(**kwargs):
            yield SimpleNamespace(get_apps=AsyncMock(return_value={TARGET:self.meta}))
        self.connect=AsyncMock(side_effect=lambda **kw:lock());self.proxy=proxy
        self.enterContext(patch.object(dt,'read_device_profiles',AsyncMock(side_effect=lambda *a:self.profiles)))
        self.emit=self.enterContext(patch.object(dt,'emit'))
        self.sign=self.enterContext(patch.object(dt,'sign_ipa',AsyncMock(side_effect=AssertionError('unexpected signing'))))
        self.install=self.enterContext(patch.object(dt,'verified_install',AsyncMock(side_effect=AssertionError('unexpected install'))))
        self.enterContext(patch.object(dt,'get_quick_profile',AsyncMock(side_effect=AssertionError('unexpected provisioning'))))
        self.enterContext(patch.object(dt,'local_renewal_identities',AsyncMock(side_effect=lambda **kwargs:self.ids)))
        self.enterContext(patch.object(dt,'signing_teams',AsyncMock(side_effect=lambda *a:self.teams)))

    def ipa(self,name='Demo.ipa',bundle=BUNDLE,build='23',cryptid=0,widget=False):
        path=self.downloads/name
        with zipfile.ZipFile(path,'w') as z:
            z.writestr('Payload/Demo.app/Info.plist',plistlib.dumps(dict(CFBundleIdentifier=bundle,
                CFBundleExecutable='Demo',CFBundleShortVersionString='1.2',CFBundleVersion=build)))
            z.writestr('Payload/Demo.app/Demo',macho(cryptid))
            if widget:
                for entry,data in extension('Widget',BUNDLE+'.widget'):z.writestr(entry,data)
        return path

    async def scan(self,route):
        self.emit.reset_mock()
        await dt.read_smart_renewal(self.args,SERIAL,self.connect,self.proxy)
        self.assertFalse(self.connect.await_args.kwargs['autopair'])
        self.assertEqual(self.emit.call_args.args,('smart-renew',))
        report=self.emit.call_args.kwargs['smartRenewal']
        self.assertEqual(report['route'],route,report)
        self.assertEqual(report['app']['bundleID'],TARGET)
        self.assertEqual(report['deviceID'],SERIAL)
        self.assertNotIn(IDENTITY,json.dumps(report))
        return report

    async def link(self,report):
        self.args.path=report['path'];self.args.renewal_sha256=report['digest']
        self.args.source_build=report['build'];self.args.omit_linked_extensions=bool(report['omissions'])
        await dt.link_existing_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy)
        self.args.path=None

    async def managed(self):
        await self.link(await self.scan('found'))
        record,archive=dt.linked_ipa_entry(SERIAL,TARGET)
        (archive.parent/'linked.json').rename(archive.parent/'entry.json')
        self.teams=[SIGNER];self.ids=KEYS
        return archive

    async def test_profile_never_requests_an_ipa(self):
        self.ids=KEYS
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('no search needed')),patch.object(dt,'inspect_ipa',side_effect=AssertionError('no IPA needed')):
            result=await self.scan('profile')
        self.assertTrue(result['app']['profileRenewable'])
        self.assertFalse(dt.library_root().exists())

    async def test_cached_profile_without_key_or_team_is_first_choice(self):
        self.ids='';self.teams=[]
        new=dict(self.old,UUID='10000000-0000-0000-0000-000000000000',ExpirationDate=datetime.now(timezone.utc)+timedelta(days=6))
        with patch.object(dt,'prepare_profile_refresh',AsyncMock(return_value=(b'profile',new))) as prepare, \
             patch.object(dt,'signing_teams',AsyncMock(side_effect=AssertionError('no key required'))):
            plan=await self.scan('profile')
        self.assertTrue(plan['app']['profileRenewable'])
        self.assertIsNone(prepare.await_args.args[2])
        self.assertIn('not needed',plan['keyStatus'])
        self.sign.assert_not_awaited();self.install.assert_not_awaited()

    async def test_missing_team_does_not_ask_for_file(self):
        for teams in ([],[dict(id='OTHERTEAM1',identity='F'*40)]):
            self.teams=teams
            plan=await self.scan('blocked')
            self.assertNotIn('path',plan)
            self.assertIn(TEAM,plan['detail'])

    async def test_ambiguous_signer_same_team_discovers_links_and_reuses_archive(self):
        self.meta['SignerIdentity']='Apple Development: Example'
        self.old['DeveloperCertificates'].append(b'another possible installed signer')
        self.ipa()
        report=await self.scan('found')
        self.assertIn('exact installed signer unknown',report['keyStatus'])
        await self.link(report)
        record,_=dt.linked_ipa_entry(SERIAL,TARGET)
        self.assertIsNone(record['identity'])
        self.assertEqual(len(record['linkedSignerCandidates']),2)
        linked=await self.scan('linked')
        self.assertEqual(linked['digest'],report['digest'])
        self.sign.assert_not_awaited()
        self.install.assert_not_awaited()

    async def test_ambiguous_signer_other_team_is_blocked(self):
        self.meta['SignerIdentity']='Apple Development: Example'
        self.old['DeveloperCertificates'].append(b'another possible installed signer')
        self.teams=[dict(id='OTHERTEAM1',identity='F'*40)]
        self.ipa()
        report=await self.scan('blocked')
        self.assertIn(TEAM,report['detail'])
        self.assertNotIn('path',report)

    async def test_no_archive_external_may_choose_exact_ipa(self):
        report=await self.scan('choose')
        self.assertTrue(report['app']['canLinkIPA'])
        self.assertNotIn('path',report)
        self.assertFalse(dt.library_root().exists())

    async def test_discovery_local_link_and_rescan(self):
        path=self.ipa()
        found=await self.scan('found')
        self.assertEqual(found['path'],str(path))
        self.assertFalse(dt.library_root().exists())
        await self.link(found);path.unlink()
        backup=self.root/'saved.p12';backup.write_bytes(b'example')
        with patch.object(dt,'renewal_sources',wraps=dt.renewal_sources) as look:
            linked=await self.scan('linked')
        self.assertFalse(look.call_args.kwargs['include_ipa'])
        self.assertEqual(linked['search']['backups'],[str(backup)])
        self.assertTrue(linked['app']['linkedRenewal'])
        self.assertEqual(found['digest'],linked['digest'])
        self.sign.assert_not_awaited();self.install.assert_not_awaited()

    async def test_extension_omission_is_explicit(self):
        self.ipa(widget=True)
        found=await self.scan('found')
        self.assertEqual(found['omissions'],[BUNDLE+'.widget'])
        await self.link(found)
        self.assertEqual(dt.linked_ipa_entry(SERIAL,TARGET)[0]['removedExtensions'],found['omissions'])
        await self.scan('linked')

    async def test_no_automatic_choice_between_matches(self):
        self.ipa();second=self.ipa('another.ipa')
        report=await self.scan('choose')
        self.assertIn('Multiple',report['detail'])
        self.assertEqual(report['search']['ipas'],[str(second),str(self.downloads/'Demo.ipa')])
        self.assertNotIn('digest',report)
        self.args.path=str(second)
        self.assertEqual((await self.scan('found'))['path'],str(second))

    async def test_recursive_search_skips_symlinks_and_bad_files(self):
        trash=self.root/'.Trash';trash.mkdir()
        path=self.ipa();outside=trash/'outside.ipa';path.rename(outside);path.symlink_to(outside)
        (self.downloads/'redirect').symlink_to(trash,target_is_directory=True)
        self.ipa('wrong.ipa',bundle='com.other.demo')
        self.ipa('old.ipa',build='21')
        self.ipa('encrypted.ipa',cryptid=1)
        (self.downloads/'invalid.ipa').write_bytes(b'invalid')
        (self.downloads/'nested').mkdir()
        await self.scan('choose')
        valid=self.ipa('nested/internal.ipa')
        self.assertEqual((await self.scan('found'))['path'],str(valid))
        self.args.path=str(path);await self.scan('choose')

    async def test_cache_source_requires_explicit_review(self):
        path=self.ipa();cache=self.root/'Library/Caches/Sideloadly';cache.mkdir(parents=True)
        path=path.rename(cache/path.name)
        self.assertEqual((await self.scan('found'))['path'],str(path))
        self.assertFalse(dt.library_root().exists())

    async def test_changed_source_does_not_save_link(self):
        path=self.ipa();found=await self.scan('found')
        with zipfile.ZipFile(path,'a') as z:z.writestr('Payload/Demo.app/different.txt',b'changed')
        with self.assertRaisesRegex(dt.DeviceError,'reviewed IPA changed'):await self.link(found)
        self.assertIsNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_unknown_or_unsupported_app_never_asks_for_file(self):
        with patch.object(dt,'renewal_source',side_effect=AssertionError('no IPA inspection')):
            self.meta['IsAppStoreVendable']=True;await self.scan('blocked')
            self.meta.pop('IsAppStoreVendable');self.meta['AppExtensions']=['widget'];await self.scan('blocked')
            self.meta.pop('AppExtensions');self.meta.pop('Entitlements');await self.scan('blocked')
            self.profiles=[];await self.scan('blocked')

    async def test_saved_managed_archive_verified_and_tamper_blocked(self):
        self.ipa();path=await self.managed()
        self.meta['AppExtensions']=['widget']
        self.assertEqual((await self.scan('cached'))['digest'],dt.file_digest(path))
        with zipfile.ZipFile(path,'a') as z:z.writestr('extra',b'changed')
        await self.scan('blocked')

    async def test_unknown_expiry_recovery_only_with_saved_key(self):
        self.ipa();await self.managed();self.profiles=[]
        await self.scan('recover')
        self.teams=[ALTERNATE];await self.scan('blocked')

    async def test_missing_managed_archive_does_not_overwrite_record(self):
        self.ipa();path=await self.managed();path.unlink();self.ids=''
        await self.scan('blocked')
        self.assertTrue((path.parent/'entry.json').exists())

    async def test_stale_app_or_build_stops_scan(self):
        self.args.source_build='22'
        with self.assertRaisesRegex(dt.DeviceError,'build changed'):await self.scan('choose')
        self.args.app_version='1.0'
        with self.assertRaisesRegex(dt.DeviceError,'version changed'):await self.scan('choose')

    async def test_livecontainer_phone_handoff(self):
        bundle='com.kdt.livecontainer.'+TEAM
        meta=dict(self.meta,ApplicationIdentifier=TEAM+'.'+bundle,CFBundleIdentifier=bundle)
        meta.pop('Entitlements')
        self.old['Entitlements']['application-identifier']=TEAM+'.'+bundle
        raw={bundle:meta}
        row=dt.annotate_profile_expiry(dt.normalize_apps(raw),raw,self.profiles,SERIAL,'')[0]
        self.assertEqual(dt.smart_renewal_plan(SERIAL,row,meta,self.profiles,'',[])['route'],'phone')

    async def test_no_linked_upgrade_after_reviewed_digest_changes(self):
        self.ipa();await self.link(await self.scan('found'))
        self.args.renewal_sha256='a'*64
        with self.assertRaisesRegex(dt.DeviceError,'archive changed'):
            await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)

    async def test_pending_update_blocks_picker(self):
        folder=dt.library_folder(SERIAL,TARGET);folder.mkdir(parents=True)
        (folder/dt.UPDATE_PENDING).write_text('{}')
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('pending target')):
            await self.scan('blocked')

    async def test_approved_profile_renewal_writes_only_profile(self):
        self.ids=KEYS
        plan=await self.scan('profile')
        self.args.action='renew';self.args.profile_only=True;self.args.approve_provisioning=True
        self.args.source_build=plan['build']
        new=dict(self.old,UUID='10000000-0000-0000-0000-000000000000',ExpirationDate=datetime.now(timezone.utc)+timedelta(days=6))
        with patch.object(dt,'prepare_profile_refresh',AsyncMock(return_value=(b'profile',new))), \
             patch.object(dt,'install_profile_refresh',AsyncMock()) as install,patch.object(dt,'quick_install',AsyncMock()) as quick:
            await dt.renew_apps(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        install.assert_awaited_once()
        self.assertEqual(install.await_args.kwargs['expected_build'],'23')
        quick.assert_not_awaited()

    async def test_reject_replaced_managed_archive_before_recovery(self):
        self.ipa();await self.managed();self.profiles=[]
        await self.scan('recover')
        self.args.action='renew';self.args.approve_provisioning=True;self.args.renewal_sha256='a'*64
        with patch.object(dt,'recover_unknown_renewal',AsyncMock()) as recover:
            with self.assertRaisesRegex(dt.DeviceError,'reviewed archive'):
                await dt.renew_apps(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
            recover.assert_not_awaited()

    async def test_no_missing_key_inference_when_profile_read_fails(self):
        with patch.object(dt,'read_device_profiles',AsyncMock(side_effect=dt.DeviceError('USB profile read failed'))), \
             patch.object(dt,'renewal_sources',side_effect=AssertionError('do not suggest files')):
            with self.assertRaisesRegex(dt.DeviceError,'USB profile read failed'):await self.scan('choose')

    async def test_missing_team_can_discover_but_never_sign(self):
        self.teams=[]
        folder=self.root/'Documents'/'Archives';folder.mkdir(parents=True)
        backup=folder/'My signing backup.P12';backup.write_bytes(b'private example')
        ipa=self.ipa().rename(folder/'unrelated-name.IPA')
        plan=await self.scan('blocked')
        self.assertIn('no valid signing key',plan['keyStatus'])
        self.assertEqual(plan['search'],dict(ipas=[str(ipa)],backups=[str(backup)],partial=False,lookedForBackups=True))
        self.assertNotIn('private example',json.dumps(plan))
        self.assertNotIn('digest',plan);self.assertNotIn('path',plan)
        self.assertFalse(dt.library_root().exists())
        self.sign.assert_not_awaited();self.install.assert_not_awaited()

    async def test_backup_metadata_only_then_recheck_original(self):
        backup=self.root/'original.p12';backup.write_bytes(b'example')
        with patch.object(Path,'open',side_effect=AssertionError('do not open a key backup')):
            report=await self.scan('choose')
        self.assertEqual(report['search']['backups'],[str(backup)])
        self.assertIn('another key',report['keyStatus'])
        self.ids=KEYS;self.teams=[SIGNER]
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('no search needed')):
            report=await self.scan('profile')
        self.assertNotIn('search',report)
        self.assertIn('compatible',report['keyStatus'])

    async def test_ignored_paths_and_hardlinks(self):
        backup=self.downloads/'saved.p12';backup.write_bytes(b'test')
        (self.downloads/'again.p12').hardlink_to(backup)
        (self.downloads/'redirect.p12').symlink_to(backup)
        (self.downloads/'empty.p12').touch()
        for folder in (self.root/'.Trash',dt.library_root()):
            folder.mkdir(parents=True)
            (folder/'skip.p12').write_bytes(b'test')
            self.ipa().rename(folder/'skip.ipa')
        report=await self.scan('choose')
        self.assertEqual(len(report['search']['backups']),1)
        self.assertTrue(backup.samefile(report['search']['backups'][0]))

    async def test_inaccessible_directory_preserves_matches(self):
        path=self.ipa()
        denied=self.root/'no access';denied.mkdir()
        scandir=dt.os.scandir
        def limited(folder):
            if folder==denied:raise PermissionError()
            return scandir(folder)
        with patch.object(dt.os,'scandir',side_effect=limited):
            report=await self.scan('found')
        self.assertEqual(report['path'],str(path))
        self.assertTrue(report['search']['partial'])

    def test_discovery_budget_is_reported(self):
        self.ipa()
        for kwargs in (dict(seconds=0),dict(max_entries=0)):
            search=dict(backups=[],partial=False)
            self.assertEqual(list(dt.renewal_sources(search,**kwargs)),[])
            self.assertTrue(search['partial'])

    async def test_backup_count_is_bounded(self):
        for i in range(35):(self.downloads/f'{i}.p12').write_bytes(b'example')
        report=await self.scan('choose')
        self.assertEqual(len(report['search']['backups']),32)
        self.assertTrue(report['search']['partial'])

    async def test_managed_key_recovery_does_not_substitute_ipa(self):
        self.ipa();await self.managed()
        self.ids='';self.teams=[ALTERNATE]
        backup=self.root/'managed.p12';backup.write_bytes(b'example')
        report=await self.scan('blocked')
        self.assertEqual(report['search']['backups'],[str(backup)])
        self.assertEqual(report['search']['ipas'],[])
        self.assertNotIn('path',report)

    async def test_explicit_selection_does_not_repeat_home_scan(self):
        self.args.path=str(self.ipa())
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('no repeated home scan')):
            report=await self.scan('found')
        self.assertNotIn('search',report)


class KeychainDiscoveryTests(unittest.IsolatedAsyncioTestCase):
    async def test_checks_valid_identities_only(self):
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',AsyncMock(return_value=KEYS.encode())) as tool:
            self.assertEqual(await dt.local_renewal_identities(strict=True),KEYS)
            tool.assert_awaited_once_with(dt.SECURITY,'find-identity','-v','-p','codesigning',timeout=10)

    async def test_keychain_failure_is_not_missing_key(self):
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',AsyncMock(side_effect=dt.DeviceError('failed'))):
            with self.assertRaisesRegex(dt.DeviceError,'Keychain could not be checked'):
                await dt.local_renewal_identities(strict=True)
            self.assertEqual(await dt.local_renewal_identities(),'')
