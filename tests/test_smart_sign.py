"""Read-only Smart Sign route and strict profile-only renewal policy."""
import argparse
from datetime import datetime,timedelta,timezone
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import AsyncMock,patch
import zipfile

import device_tools as dt
from test_signing import BUNDLE,TEAM,IDENTITY,profile,macho

SERIAL='DEVICE-A'
TARGET=BUNDLE+'.'+TEAM
APP_ID=TEAM+'.'+TARGET
OTHER='OTHERTEAM1'
KEY='A'*40


class SmartSignTests(unittest.TestCase):
    def setUp(self):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        self.root=Path(temp.name)
        root=patch.object(dt,'library_root',return_value=self.root/'library');root.start();self.addCleanup(root.stop)
        self.source=dict(bundleID=BUNDLE,version='1.2',buildVersion='23',extensions=[])
        self.old=profile(ExpirationDate=datetime.now(timezone.utc)+timedelta(days=1),
                         UUID='00000000-0000-0000-0000-000000000001')
        self.old['Entitlements']['application-identifier']=APP_ID
        self.raw={TARGET:dict(CFBundleIdentifier=TARGET,CFBundleDisplayName='Demo',
                            CFBundleShortVersionString='1.2',CFBundleVersion='23',
                            ApplicationIdentifier=APP_ID,TeamIdentifier=TEAM,SignerIdentity=IDENTITY,
                            Entitlements={'application-identifier':APP_ID,'com.apple.developer.team-identifier':TEAM,
                                          'get-task-allow':True,'keychain-access-groups':[APP_ID]})}
        self.identities=f'  1) {IDENTITY} "Apple Development: Test"'
        self.teams=[dict(id=TEAM,identity=IDENTITY)]
    def report(self,**kw):
        return dt.smart_sign_report(kw.pop('source',self.source),SERIAL,kw.pop('raw',self.raw),kw.pop('profiles',[self.old]),
                                    kw.pop('identities',self.identities),kw.pop('teams',self.teams),**kw)
    def kinds(self,**kw):
        return [o['kind'] for o in self.report(**kw)['options']]
    def test_profile_only_first_and_no_writes(self):
        report=self.report()
        self.assertEqual(report['options'][0]['kind'],'profile')
        self.assertEqual(report['options'][0]['bundleID'],TARGET)
        self.assertEqual(report['options'][0]['build'],'23')
        self.assertFalse((self.root/'library').exists())
    def test_same_team_other_key_can_link_but_not_profile_renew(self):
        self.assertEqual(self.kinds(identities='',teams=[dict(id=TEAM,identity=KEY)]),['link','new'])
    def test_ambiguous_signer_with_same_team_key_can_link(self):
        self.raw[TARGET]['SignerIdentity']='Apple Development: Example'
        self.old['DeveloperCertificates'].append(b'another possible installed signer')
        self.assertEqual(self.kinds(identities='',teams=[dict(id=TEAM,identity=KEY)]),['link','new'])
    def test_other_team_never_updates_existing_app(self):
        report=self.report(identities='',teams=[dict(id=OTHER,identity=KEY)])
        self.assertEqual([o['kind'] for o in report['options']],['blocked','new'])
        self.assertIn(TEAM,report['options'][0]['detail'])
    def test_no_keys(self):
        self.assertEqual(self.kinds(identities='',teams=[]),['blocked','blocked'])
    def test_exact_build_required_for_external_link(self):
        self.source['buildVersion']='24'
        report=self.report(identities='',teams=[dict(id=TEAM,identity=KEY)])
        self.assertEqual(report['options'][0]['kind'],'blocked')
        self.assertIn('version/build',report['options'][0]['detail'])
    def test_app_store_not_a_renewal_candidate(self):
        self.raw[TARGET]['IsAppStoreVendable']=True
        self.assertEqual(self.kinds(),['blocked','new'])
    def test_display_name_not_proof(self):
        metadata=self.raw.pop(TARGET);self.raw['com.other.demo']=metadata
        self.assertEqual(self.kinds(),['new'])
    def test_source_extension_explicit_omission(self):
        self.source['extensions']=[dict(bundleID=BUNDLE+'.widget')]
        report=self.report(identities='',teams=[dict(id=TEAM,identity=KEY)])
        self.assertEqual(report['options'][0]['kind'],'link')
        self.assertIn('explicitly omitted',report['options'][0]['detail'])
    def test_installed_extension_blocks_external(self):
        self.raw[TARGET]['AppExtensions']=['Widget']
        self.assertEqual(self.kinds(identities='',teams=[dict(id=TEAM,identity=KEY)]),['blocked','new'])
    def test_developer_mode_off(self):
        self.assertEqual(self.kinds(developer_mode=False),['blocked','blocked'])
    def test_encrypted_source_keeps_profile_only(self):
        self.assertEqual(self.kinds(source_error='Encrypted executable'),['profile','blocked'])
        self.assertEqual(self.kinds(source_error='Encrypted executable',identities='',teams=[dict(id=TEAM,identity=KEY)]),['blocked','blocked'])
    def test_detect_macho_in_archive(self):
        for cryptid in (0,1):
            path=self.root/f'{cryptid}.ipa'
            with zipfile.ZipFile(path,'w') as archive:
                archive.writestr('Payload/Demo.app/Info.plist',plistlib.dumps(dict(CFBundleIdentifier=BUNDLE,CFBundleExecutable='Demo')))
                archive.writestr('Payload/Demo.app/Demo',macho(cryptid))
            dt.inspect_ipa(path)
            error=dt.smart_ipa_executable_error(path)
            if cryptid:self.assertIn('encrypted executable',error)
            else:self.assertIsNone(error)
    def test_pending_managed_never_reinstalls(self):
        with patch.object(dt,'has_pending_update',return_value=True):
            self.assertEqual(self.kinds(),['profile','blocked','new'])
    def test_managed_newer_update_prefers_existing_identity(self):
        self.source['buildVersion']='24'
        record=dict(original=BUNDLE,version='1.2',team=TEAM,identity=IDENTITY,identifier=APP_ID)
        with patch.object(dt,'library_entry',return_value=(record,self.root/'saved.ipa')),patch.object(dt,'record_build',return_value='23'):
            self.assertEqual(self.kinds(),['update','profile','new'])
    def test_managed_missing_saved_key_not_update(self):
        self.source['buildVersion']='24'
        record=dict(original=BUNDLE,version='1.2',team=TEAM,identity=KEY,identifier=APP_ID)
        with patch.object(dt,'library_entry',return_value=(record,self.root/'saved.ipa')),patch.object(dt,'record_build',return_value='23'):
            self.assertEqual(self.kinds(),['profile','blocked','new'])


class StrictProfileRenewal(unittest.IsolatedAsyncioTestCase):
    async def test_no_ipa_fallback_on_profile_failure(self):
        args=argparse.Namespace(action='renew',bundle=TARGET,approve_provisioning=True,profile_only=True,
                                app_version='1.2',source_build='23')
        row=dict(version='1.2',profileExpiry=100,name='Demo')
        meta=dict(CFBundleVersion='23')
        with patch.object(dt,'read_renewal_target',AsyncMock(return_value=(row,meta,[]))), \
             patch.object(dt,'local_renewal_identities',AsyncMock(return_value='')), \
             patch.object(dt,'direct_profile_choice',side_effect=dt.DeviceError('Missing key')), \
             patch.object(dt,'emit'),patch.object(dt,'library_entry') as saved,patch.object(dt,'quick_install',AsyncMock()) as install:
            with self.assertRaisesRegex(dt.DeviceError,'No IPA was installed'):
                await dt.renew_apps(args,SERIAL,None,None,None,None)
            saved.assert_not_called();install.assert_not_awaited()
    async def test_changed_build_blocks_before_provisioning(self):
        args=argparse.Namespace(action='renew',bundle=TARGET,approve_provisioning=True,profile_only=True,
                                app_version='1.2',source_build='23')
        row=dict(version='1.2',profileExpiry=100,name='Demo')
        with patch.object(dt,'read_renewal_target',AsyncMock(return_value=(row,dict(CFBundleVersion='24'),[]))), \
             patch.object(dt,'prepare_profile_refresh',AsyncMock()) as prepare:
            with self.assertRaisesRegex(dt.DeviceError,'version/build'):
                await dt.renew_apps(args,SERIAL,None,None,None,None)
            prepare.assert_not_awaited()
