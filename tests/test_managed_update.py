"""Managed IPA update safety contracts. No real device, signing key or Xcode."""
import argparse
import asyncio
import copy
import json
import os
import plistlib
import tempfile
import types
import unittest
import zipfile
from pathlib import Path
from unittest.mock import AsyncMock, patch

import device_tools as dt
from test_quick_install import dev_profile, SERIAL, TEAM, IDENTITY, TEAM_ROW
from test_signing import BUNDLE, macho

ORIGINAL = dt.quick_bundle_id(BUNDLE, TEAM)
CLONE = dt.quick_bundle_id(BUNDLE, TEAM, 'a'*32)


def make_ipa(path, version='1.0', build='10', bundle=BUNDLE):
    with zipfile.ZipFile(path,'w') as z:
        z.writestr('Payload/Demo.app/Info.plist',plistlib.dumps({
            'CFBundleIdentifier':bundle,'CFBundleExecutable':'Demo',
            'CFBundleDisplayName':'Demo','CFBundleShortVersionString':version,'CFBundleVersion':build}))
        z.writestr('Payload/Demo.app/Demo',macho())
    return path


class UpdatePolicy(unittest.TestCase):
    def test_targets_require_exact_unique_version_build(self):
        good=json.dumps(dict(bundle=ORIGINAL,version='1.0',build='10'))
        self.assertEqual(dt.parse_update_targets([good])[0]['bundle'],ORIGINAL)
        for bad in ([],[good,good], [good]*33, ['null'], ['{}'], [json.dumps(dict(bundle='bad id',version='1',build='1'))],
                    [json.dumps(dict(bundle=ORIGINAL,version='Unknown',build='1'))],
                    [json.dumps(dict(bundle=ORIGINAL,version='1',build='bad'))]):
            with self.assertRaises(dt.DeviceError):
                dt.parse_update_targets(bad)

    def test_version_order(self):
        self.assertTrue(dt.update_is_newer('6.10','1','6.9','999'))
        self.assertTrue(dt.update_is_newer('6.34.0','1282.0.216','6.34','1282.0.215'))
        for v,b in [('6.34','1282.0.215'),('6.34.0','1282.0.214'),('6.33','9999')]:
            self.assertFalse(dt.update_is_newer(v,b,'6.34.0','1282.0.215'))
        with self.assertRaises(dt.DeviceError):
            dt.update_is_newer('Unknown','1','1','1')


class ManagedUpdateTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name)
        self.incoming=make_ipa(self.root/'new.ipa','2.0','20')
        self.before=self.incoming.read_bytes()
        self.raw={}
        self.profiles=[]
        self.saved={}
        self.events=[]
        self.installations=[]
        self.signed=[]
        self.devices=AsyncMock(return_value=[types.SimpleNamespace(serial=SERIAL,is_usb=True)])
        class Lock:
            udid=SERIAL
            has_developer_mode=True
            async def get_developer_mode_status(self):return True
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
        self.connect=AsyncMock(return_value=Lock())
        owner=self
        class Proxy:
            def __init__(self,**kwargs):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def get_apps(self,**kwargs):return copy.deepcopy(owner.raw)
        self.proxy=Proxy
        for key,value in [
            ('library_root',lambda:self.root/'library'),
            ('emit',lambda event,**fields:self.events.append((event,fields))),
            ('read_device_profiles',AsyncMock(side_effect=self.read_profiles)),
            ('signing_teams',AsyncMock(return_value=[TEAM_ROW])),
            ('prepare_rename_profile',AsyncMock(return_value=self.root/'profile.mobileprovision')),
            ('sign_ipa',AsyncMock(side_effect=self.fake_sign)),
            ('verified_install',AsyncMock(side_effect=self.fake_install))]:
            cm=patch.object(dt,key,value);cm.start();self.addCleanup(cm.stop)
        for index,bundle in enumerate((ORIGINAL,CLONE)):
            folder=dt.library_folder(SERIAL,bundle);folder.mkdir(parents=True)
            old=make_ipa(folder/('b'*32+'.ipa'))
            rec=dict(bundle=bundle,original=BUNDLE,team=TEAM,identity=IDENTITY,
                     identifier=TEAM+'.'+bundle,sha256=dt.file_digest(old),file=old.name,
                     version='1.0',name='Demo',allowReduced=False,installedAt='fixture')
            if bundle==CLONE:
                rec['clone']='a'*32;rec['displayName']='Demo Copy'
            dt.write_private_json(folder/'entry.json',rec)
            self.saved[bundle]=(rec,old)
            self.raw[bundle]=dict(ApplicationIdentifier=TEAM+'.'+bundle,SignerIdentity=IDENTITY,
                CFBundleShortVersionString='1.0',CFBundleVersion='10',
                CFBundleDisplayName='Demo' if index==0 else 'Demo Copy')
            self.profiles.append(dev_profile(bundle))
        self.raw['com.example.unrelated']=dict(CFBundleDisplayName='Demo',CFBundleShortVersionString='1.0',CFBundleVersion='10')

    async def read_profiles(self,*args,**kwargs):return copy.deepcopy(self.profiles)

    async def fake_sign(self,args,serial,**kwargs):
        bundle=args.new_bundle
        self.signed.append(bundle)
        self.assertEqual(args.bundle,BUNDLE)
        self.assertEqual(kwargs['preferred_identity'],IDENTITY)
        self.assertEqual(kwargs['required_team'],TEAM)
        self.assertFalse(args.allow_reduced)
        self.assertEqual(Path(args.path).read_bytes(),self.before)
        Path(args.output).write_bytes(b'signed fixture')
        source=dt.inspect_ipa(args.path)
        return dict(bundleID=bundle,version=source['version'],buildVersion=source['buildVersion'],
                    name=args.display_name,profile=True,resources=True,size=14,
                    signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+bundle,
                    renameProfile=copy.deepcopy(args.rename_base))

    async def fake_install(self,lock,path,candidate,developer,serial,list_devices,progress,*,before_install,upgrade=True):
        bundle=candidate['bundleID']
        self.assertTrue(developer)
        self.assertEqual(serial,SERIAL)
        # Every selected archive was signed before the first install.
        self.assertTrue(self.signed)
        await before_install()
        self.assertIsNone(dt.library_entry(SERIAL,bundle))
        self.assertEqual(dt.library_entry(SERIAL,bundle,include_pending=True),self.saved[bundle])
        self.installations.append(bundle)
        self.raw[bundle].update(CFBundleShortVersionString=candidate['version'],
                                CFBundleVersion=candidate['buildVersion'])

    def args(self,bundles=(ORIGINAL,CLONE),**overrides):
        args=dict(path=str(self.incoming),bundle=BUNDLE,app_version='2.0',source_build='20',
                  device=SERIAL,approve_provisioning=True,allow_reduced=False,
                  update_target=[json.dumps(dict(bundle=b,version='1.0',build='10')) for b in bundles])
        args.update(overrides)
        return argparse.Namespace(**args)

    async def run_update(self,args=None):
        await dt.managed_update_apps(args or self.args(),SERIAL,self.devices,self.connect,self.proxy,lambda _:None)

    def assert_old(self,bundle):
        self.assertEqual(dt.library_entry(SERIAL,bundle),self.saved[bundle])
        self.assertTrue(self.saved[bundle][1].is_file())
        self.assertEqual(len(list(self.saved[bundle][1].parent.glob('*.ipa'))),1)

    def assert_new(self,bundle):
        rec,path=dt.library_entry(SERIAL,bundle)
        self.assertEqual(rec['version'],'2.0')
        self.assertEqual(dt.record_build(rec,path),'20')
        self.assertEqual(path.read_bytes(),self.before)
        self.assertEqual(rec['identity'],IDENTITY)
        self.assertEqual(rec['identifier'],TEAM+'.'+bundle)
        self.assertEqual(rec.get('clone'),self.saved[bundle][0].get('clone'))
        self.assertEqual(rec.get('displayName'),self.saved[bundle][0].get('displayName'))
        self.assertFalse(dt.has_pending_update(SERIAL,bundle))
        self.assertEqual(len(list(path.parent.glob('*.ipa'))),1)

    async def test_updates_two_copies_without_new_ids(self):
        await self.run_update()
        self.assertEqual(self.signed,[ORIGINAL,CLONE])
        self.assertEqual(self.installations,[ORIGINAL,CLONE])
        for b in (ORIGINAL,CLONE):self.assert_new(b)
        self.assertEqual(self.raw['com.example.unrelated']['CFBundleVersion'],'10')
        self.assertEqual(self.incoming.read_bytes(),self.before)

    async def test_one_selected_leaves_other_untouched(self):
        await self.run_update(self.args((CLONE,)))
        self.assertEqual(self.installations,[CLONE]);self.assert_old(ORIGINAL);self.assert_new(CLONE)

    async def test_wrong_origin_stops_before_signing(self):
        bad=make_ipa(self.root/'other.ipa','2.0','20','com.example.other')
        with self.assertRaisesRegex(dt.DeviceError,'not a matching managed installation'):
            await self.run_update(self.args(path=str(bad),bundle='com.example.other'))
        dt.sign_ipa.assert_not_awaited();dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_missing_second_target_stops_all_before_signing(self):
        self.raw.pop(CLONE)
        with self.assertRaises(dt.DeviceError):await self.run_update()
        dt.sign_ipa.assert_not_awaited();dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_changed_build_and_signer_rejected(self):
        self.raw[CLONE]['CFBundleVersion']='11'
        with self.assertRaises(dt.DeviceError):await self.run_update()
        self.raw[CLONE]['CFBundleVersion']='10'
        self.raw[CLONE]['SignerIdentity']='F'*40
        with self.assertRaises(dt.DeviceError):await self.run_update()
        dt.sign_ipa.assert_not_awaited();dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_missing_original_key_blocks_batch(self):
        dt.signing_teams.side_effect = None
        dt.signing_teams.return_value = []
        with self.assertRaisesRegex(dt.DeviceError, 'Restore certificate'):
            await self.run_update()
        dt.sign_ipa.assert_not_awaited()
        dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL)
        self.assert_old(CLONE)

    async def test_corrupt_saved_ipa_blocks_batch(self):
        self.saved[CLONE][1].write_bytes(b'bad')
        with self.assertRaisesRegex(dt.DeviceError,'integrity'):await self.run_update()
        dt.sign_ipa.assert_not_awaited();dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL)

    async def test_second_signing_failure_never_installs_first(self):
        async def fail_second(args,serial,**kwargs):
            if args.new_bundle==CLONE:raise dt.DeviceError('Signing rejected')
            return await self.fake_sign(args,serial,**kwargs)
        dt.sign_ipa.side_effect=fail_second
        with self.assertRaisesRegex(dt.DeviceError,'Updated and verified 0 of 2'):await self.run_update()
        dt.verified_install.assert_not_awaited()
        self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_recheck_after_upload_blocks_stale_target(self):
        async def change(lock,path,candidate,developer,serial,list_devices,progress,*,before_install,upgrade=True):
            self.raw[candidate['bundleID']]['CFBundleVersion']='11'
            await before_install()
            self.fail('Install must not be reached')
        dt.verified_install.side_effect=change
        with self.assertRaisesRegex(dt.DeviceError,'version or build changed'):await self.run_update()
        dt.verified_install.assert_awaited_once()
        self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_disconnect_before_install_preserves_both_originals(self):
        dt.verified_install.side_effect=ConnectionError('USB disconnected before verification')
        with self.assertRaises(dt.DeviceError):await self.run_update()
        dt.verified_install.assert_awaited_once();self.assert_old(ORIGINAL);self.assert_old(CLONE)

    async def test_interrupted_second_install_preserves_pending_and_first_success(self):
        async def interrupted(lock,path,candidate,developer,serial,list_devices,progress,*,before_install,upgrade=True):
            if candidate['bundleID']==ORIGINAL:
                await self.fake_install(lock,path,candidate,developer,serial,list_devices,progress,before_install=before_install,upgrade=True)
            else:
                await before_install()
                raise ConnectionError('USB lost during install')
        dt.verified_install.side_effect=interrupted
        with self.assertRaisesRegex(dt.DeviceError,'Updated and verified 1 of 2'):await self.run_update()
        self.assert_new(ORIGINAL)
        self.assertIsNone(dt.library_entry(SERIAL,CLONE))
        self.assertEqual(dt.library_entry(SERIAL,CLONE,include_pending=True),self.saved[CLONE])
        self.assertEqual(len(list(self.saved[CLONE][1].parent.glob('*.ipa'))),2)
        marker=self.saved[CLONE][1].parent/dt.UPDATE_PENDING
        self.assertTrue(marker.exists())
        # A live journal is never reconciled.
        self.assertIsNone(dt.abandoned_update_journal(SERIAL,CLONE))
        with patch.object(dt.os,'kill',side_effect=ProcessLookupError):
            journal=dt.abandoned_update_journal(SERIAL,CLONE)
            self.assertIsNotNone(journal)
            # Seeing the old version alone must not discard an in-flight update.
            self.assertFalse(dt.reconcile_update_record(SERIAL,CLONE,self.raw,self.profiles,journal_data=journal))
            self.assertTrue(marker.exists())
            self.raw[CLONE].update(CFBundleShortVersionString='2.0',CFBundleVersion='20')
            self.assertTrue(dt.reconcile_update_record(SERIAL,CLONE,self.raw,self.profiles,journal_data=journal))
        self.assert_new(CLONE)

    async def test_explicit_review_keeps_old_when_confirmed(self):
        async def interrupted(*args,before_install,**kwargs):
            await before_install()
            raise ConnectionError('lost acknowledgement')
        dt.verified_install.side_effect=interrupted
        with self.assertRaises(dt.DeviceError):await self.run_update(self.args((CLONE,)))
        with patch.object(dt.os,'kill',side_effect=ProcessLookupError):
            journal=dt.abandoned_update_journal(SERIAL,CLONE)
            self.assertFalse(dt.reconcile_update_record(SERIAL,CLONE,self.raw,self.profiles,journal_data=journal))
            self.assertTrue(dt.reconcile_update_record(SERIAL,CLONE,self.raw,self.profiles,journal_data=journal,allow_old=True))
        self.assert_old(CLONE);self.assert_old(ORIGINAL)

    async def test_equal_version_and_unapproved_batch_rejected(self):
        same=make_ipa(self.root/'same.ipa','1.0','10')
        with self.assertRaisesRegex(dt.DeviceError,'newer version or build'):
            await self.run_update(self.args(path=str(same),app_version='1.0',source_build='10'))
        with self.assertRaises(dt.DeviceError):await self.run_update(self.args(approve_provisioning=False))
        dt.sign_ipa.assert_not_awaited();dt.verified_install.assert_not_awaited()

    async def test_refresh_lists_only_library_proven_origin(self):
        rows=dt.annotate_library([dict(bundleID=b,version='1.0',profileExpiry=1) for b in self.raw],SERIAL,self.raw)
        by={row['bundleID']:row for row in rows}
        for b in (ORIGINAL,CLONE):
            self.assertEqual(by[b]['updateOriginal'],BUNDLE)
            self.assertTrue(by[b]['updateReady'])
            self.assertEqual(by[b]['updateBuild'],'10')
        self.assertNotIn('updateOriginal',by['com.example.unrelated'])
