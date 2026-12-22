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
        self.enterContext(patch.object(dt,'local_renewal_identities',AsyncMock(side_effect=lambda:self.ids)))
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

    async def test_missing_team_does_not_ask_for_file(self):
        for teams in ([],[dict(id='OTHERTEAM1',identity='F'*40)]):
            self.teams=teams
            with patch.object(dt,'renewal_sources',side_effect=AssertionError('no archive can fix this')):
                plan=await self.scan('blocked')
            self.assertIn(TEAM,plan['detail'])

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
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('use the link')):
            linked=await self.scan('linked')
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
        self.assertIn('Multiple',(await self.scan('choose'))['detail'])
        self.args.path=str(second)
        self.assertEqual((await self.scan('found'))['path'],str(second))

    async def test_downloads_not_recursive_symlinks_and_bad_files_skipped(self):
        path=self.ipa();outside=self.root/'outside.ipa';path.rename(outside);path.symlink_to(outside)
        self.ipa('wrong.ipa',bundle='com.other.demo')
        self.ipa('old.ipa',build='21')
        self.ipa('encrypted.ipa',cryptid=1)
        (self.downloads/'invalid.ipa').write_bytes(b'invalid')
        (self.downloads/'nested').mkdir()
        self.ipa('nested/internal.ipa')
        await self.scan('choose')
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
        with patch.object(dt,'renewal_sources',side_effect=AssertionError('no file request')):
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
