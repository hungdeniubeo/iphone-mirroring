"""External-link adoption stays local until an explicit, verified iOS upgrade."""
import argparse
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
import hashlib
from pathlib import Path
import plistlib
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch
import zipfile

import device_tools as dt
from test_signing import BUNDLE, TEAM, IDENTITY, profile, macho

SERIAL='DEVICE-A'
TARGET=BUNDLE+'.'+TEAM
APP_ID=TEAM+'.'+TARGET
NEW_CERT=b'new test certificate'
NEW_KEY=hashlib.sha1(NEW_CERT).hexdigest().upper()
SECOND_CERT=b'another possible installed signer'
SECOND_KEY=hashlib.sha1(SECOND_CERT).hexdigest().upper()


class ExternalLinkTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        self.root=Path(temp.name)
        self.source=self.root/'source.ipa'
        with zipfile.ZipFile(self.source,'w') as z:
            z.writestr('Payload/Demo.app/Info.plist',plistlib.dumps({
                'CFBundleIdentifier':BUNDLE,'CFBundleExecutable':'Demo','CFBundleName':'Demo',
                'CFBundleShortVersionString':'1.2','CFBundleVersion':'23'}))
            z.writestr('Payload/Demo.app/Demo',macho())
        self.ent={'application-identifier':APP_ID,'com.apple.developer.team-identifier':TEAM,
                  'get-task-allow':True,'keychain-access-groups':[APP_ID]}
        self.old=profile(ExpirationDate=datetime.now(timezone.utc)+timedelta(days=1))
        self.old['Entitlements']['application-identifier']=APP_ID
        self.raw={TARGET:{'CFBundleIdentifier':TARGET,'CFBundleDisplayName':'Demo',
                   'CFBundleShortVersionString':'1.2','CFBundleVersion':'23',
                   'ApplicationIdentifier':APP_ID,'TeamIdentifier':TEAM,'Entitlements':self.ent,
                   'SignerIdentity':IDENTITY}}
        self.profiles=[self.old]
        self.args=argparse.Namespace(bundle=TARGET,app_version='1.2',path=str(self.source),omit_linked_extensions=False,approve_provisioning=True)
        root=patch.object(dt,'library_root',return_value=self.root/'library');root.start();self.addCleanup(root.stop)
        p=patch.object(dt,'emit');p.start();self.addCleanup(p.stop)
        self.devices=AsyncMock(return_value=[SimpleNamespace(serial=SERIAL,is_usb=True)])
        @asynccontextmanager
        async def lockdown():
            yield SimpleNamespace(udid=SERIAL,has_developer_mode=False)
        @asynccontextmanager
        async def proxy(**kwargs):
            yield SimpleNamespace(get_apps=AsyncMock(return_value=self.raw))
        self.connect=AsyncMock(side_effect=lambda **kw:lockdown());self.proxy=proxy
        p=patch.object(dt,'read_device_profiles',AsyncMock(side_effect=lambda *a:self.profiles));p.start();self.addCleanup(p.stop)

    async def link(self):
        await dt.link_existing_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy)

    async def test_link_without_key_does_not_install_or_enable_batch(self):
        with patch.object(dt,'signing_teams',AsyncMock(side_effect=AssertionError('must not read keys'))), patch.object(dt,'sign_ipa',AsyncMock(side_effect=AssertionError('must not sign'))):
            await self.link()
        record,archive=dt.linked_ipa_entry(SERIAL,TARGET)
        self.assertEqual(archive.read_bytes(),self.source.read_bytes())
        self.assertEqual(record['identifier'],APP_ID)
        self.assertEqual(record['team'],TEAM)
        self.assertEqual(record['identity'],IDENTITY)
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertIsNone(dt.linked_ipa_entry('other-phone',TARGET))
        rows=dt.annotate_profile_expiry(dt.normalize_apps(self.raw),self.raw,self.profiles,SERIAL,'')
        row=dt.annotate_library(rows,SERIAL,self.raw)[0]
        self.assertTrue(row['linkedRenewal'])
        self.assertTrue(row['externalLinked'])
        self.assertFalse(row.get('renewable',False))
        self.assertFalse(row.get('librarySaved',False))

    def ambiguous_signer(self):
        self.old['DeveloperCertificates'].append(SECOND_CERT)
        self.raw[TARGET]['SignerIdentity']='Apple Development: Example'

    async def test_ambiguous_signer_link_saves_evidence_not_a_guessed_identity(self):
        self.ambiguous_signer()
        with patch.object(dt,'signing_teams',AsyncMock(side_effect=AssertionError('must not sign'))):
            await self.link()
        record,archive=dt.linked_ipa_entry(SERIAL,TARGET)
        self.assertIsNone(record['identity'])
        self.assertEqual(record['linkedSignerCandidates'],sorted([IDENTITY,SECOND_KEY]))
        self.assertIsNone(dt.validate_library_record(record,archive.parent,TARGET))
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertFalse(dt.annotate_library(dt.annotate_profile_expiry(dt.normalize_apps(self.raw),
            self.raw,self.profiles,SERIAL,''),SERIAL,self.raw)[0].get('renewable',False))

    async def test_ambiguous_signer_with_wrong_live_fingerprint_is_blocked(self):
        self.ambiguous_signer()
        self.raw[TARGET]['SignerIdentity']='F'*40
        with self.assertRaisesRegex(dt.DeviceError,'development app'):
            await self.link()
        self.assertIsNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_changed_signer_evidence_stops_before_signing(self):
        self.ambiguous_signer()
        await self.link()
        self.old['DeveloperCertificates'].append(b'changed third signer')
        with patch.object(dt,'sign_ipa',AsyncMock()) as signer, patch.object(dt,'verified_install',AsyncMock()) as installer:
            with self.assertRaisesRegex(dt.DeviceError,'signing identity changed'):
                await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        signer.assert_not_awaited()
        installer.assert_not_awaited()

    async def test_ambiguous_signer_without_same_team_key_is_blocked(self):
        self.ambiguous_signer()
        await self.link()
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':'OTHERTEAM1','identity':NEW_KEY}])), patch.object(dt,'verified_install',AsyncMock()) as installer, patch.object(dt,'sign_ipa',AsyncMock()) as signer:
            with self.assertRaisesRegex(dt.DeviceError,'original Apple Team '+TEAM):
                await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        signer.assert_not_awaited()
        installer.assert_not_awaited()

    async def test_ambiguous_signer_allows_same_team_upgrade_without_uninstall(self):
        self.ambiguous_signer()
        await self.assert_same_team_upgrade()
        record,_=dt.library_entry(SERIAL,TARGET)
        self.assertEqual(record['identity'],NEW_KEY)
        self.assertNotIn('linkedSignerCandidates',record)

    async def test_wrong_build_does_not_create_link(self):
        self.raw[TARGET]['CFBundleVersion']='24'
        with self.assertRaisesRegex(dt.DeviceError,'version/build'):
            await self.link()
        self.assertIsNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_source_names_are_not_enough(self):
        self.assertTrue(dt.external_source_matches(BUNDLE,TARGET,TEAM))
        self.assertTrue(dt.external_source_matches(TARGET,TARGET,TEAM))
        self.assertFalse(dt.external_source_matches(BUNDLE,TARGET,'OTHERTEAM1'))
        self.assertFalse(dt.external_source_matches('com.other.demo',TARGET,TEAM))
        self.raw[TARGET]['IsAppStoreVendable']=True
        with self.assertRaisesRegex(dt.DeviceError,'development app'):
            await self.link()

    async def test_missing_original_team_key_stops_before_signing(self):
        await self.link()
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':'OTHERTEAM1','identity':NEW_KEY}])), patch.object(dt,'sign_ipa',AsyncMock()) as sign:
            with self.assertRaisesRegex(dt.DeviceError,'original Apple Team '+TEAM):
                await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        sign.assert_not_awaited()
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertIsNotNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_missing_entitlements_and_extensions_refused(self):
        await self.link()
        self.raw[TARGET].pop('Entitlements')
        with self.assertRaisesRegex(dt.DeviceError,'installed entitlements'):
            await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        self.raw[TARGET]['Entitlements']=self.ent
        self.raw[TARGET]['PlugIns']=['widget']
        with self.assertRaisesRegex(dt.DeviceError,'installed extensions'):
            await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)

    async def test_new_same_team_key_only_after_verified_upgrade(self):
        await self.assert_same_team_upgrade()

    async def assert_same_team_upgrade(self):
        await self.link()
        new=dict(self.old,DeveloperCertificates=[NEW_CERT],ExpirationDate=datetime.now(timezone.utc)+timedelta(days=7))
        self.assertTrue(dt.linked_profile_compatible(new,self.old,TARGET,SERIAL,NEW_KEY))
        self.assertFalse(dt.linked_profile_compatible(new,self.old,TARGET,SERIAL,IDENTITY))
        different=dict(new,Entitlements=dict(new['Entitlements'],**{'aps-environment':'development'}))
        self.assertFalse(dt.linked_profile_compatible(different,self.old,TARGET,SERIAL,NEW_KEY))
        self.assertIsNone(dt.latest_matching_profile([self.old,new],TARGET,SERIAL,{'SignerIdentity':'Apple Development: Example'}))
        self.assertEqual(dt.latest_matching_profile([self.old,new],TARGET,SERIAL,{'SignerIdentity':NEW_KEY}),new)
        async def sign(args,*a,**kw):
            self.assertEqual(args.new_bundle,TARGET)
            self.assertEqual(args.renew_identifier,APP_ID)
            self.assertEqual(args.recovery_entitlements,self.ent)
            self.assertTrue(args.require_no_embedded)
            self.assertEqual(kw['preferred_identity'],NEW_KEY)
            self.assertTrue(args.recovery_validator(new))
            return dict(bundleID=TARGET,version='1.2',buildVersion='23',name='Demo',profile=True,resources=True,
                        signingIdentity=NEW_KEY,signingIdentifier=APP_ID,signingTeam=TEAM,
                        profileEvidence=dt.issued_profile_evidence(new,self.ent))
        async def install(*args,**kw):
            self.assertTrue(kw['upgrade'])
            await kw['before_install']()
            self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM,'identity':NEW_KEY}])), patch.object(dt,'sign_ipa',AsyncMock(side_effect=sign)), patch.object(dt,'verified_install',AsyncMock(side_effect=install)) as installer, patch.object(dt,'verify_installed_candidate',AsyncMock()) as verify:
            await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        installer.assert_awaited_once()
        verify.assert_awaited_once()
        record,archive=dt.library_entry(SERIAL,TARGET)
        self.assertEqual(record['identity'],NEW_KEY)
        self.assertEqual(archive.read_bytes(),self.source.read_bytes())
        self.assertIsNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_unverified_upgrade_retains_link_without_promotion(self):
        await self.link()
        candidate=dict(bundleID=TARGET,version='1.2',buildVersion='23',name='Demo',profile=True,resources=True,
                       signingIdentity=NEW_KEY,signingIdentifier=APP_ID,signingTeam=TEAM,
                       profileEvidence={'expiry':datetime.now(timezone.utc).timestamp()+86400*7})
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM,'identity':NEW_KEY}])), patch.object(dt,'sign_ipa',AsyncMock(return_value=candidate)), patch.object(dt,'verified_install',AsyncMock()) as install, patch.object(dt,'verify_installed_candidate',AsyncMock(side_effect=dt.InstallReadbackUnverified('uncertain'))):
            with self.assertRaises(dt.InstallReadbackUnverified):
                await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        install.assert_awaited_once()
        self.assertIsNone(dt.library_entry(SERIAL,TARGET))
        self.assertIsNotNone(dt.linked_ipa_entry(SERIAL,TARGET))

    async def test_tampered_link_stops_before_signing(self):
        await self.link()
        dt.linked_ipa_entry(SERIAL,TARGET)[1].write_bytes(b'tampered')
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM,'identity':NEW_KEY}])), patch.object(dt,'sign_ipa',AsyncMock()) as sign:
            with self.assertRaisesRegex(dt.DeviceError,'integrity'):
                await dt.renew_linked_ipa(self.args,SERIAL,self.devices,self.connect,self.proxy,None)
        sign.assert_not_awaited()

if __name__=='__main__':unittest.main()
