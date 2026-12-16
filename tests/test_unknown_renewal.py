import argparse
import unittest
from unittest.mock import AsyncMock, patch
import device_tools as dt
from test_profile_renewal import BUNDLE, TEAM, SERIAL, IDENTIFIER, CERT, FINGERPRINT, profile, replacement

RECORD=dict(identifier=IDENTIFIER,team=TEAM,identity=FINGERPRINT)
META=dict(ApplicationIdentifier=IDENTIFIER,TeamIdentifier=TEAM,CFBundleVersion='1')

class UnknownRenewalTests(unittest.IsolatedAsyncioTestCase):
    def test_explicit_signer_can_exclude_stale_profile(self):
        old=profile();stale=replacement();stale['DeveloperCertificates']=[b'other']
        grants,expiry,ent=dt.unknown_renewal_evidence(BUNDLE,dict(META,SignerIdentity=FINGERPRINT),[old,stale],SERIAL,RECORD)
        self.assertEqual(grants,old['Entitlements'])
        self.assertEqual(expiry,dt.profile_date(old).timestamp())
        self.assertIsNone(ent)

    def test_ambiguous_signer_rejected(self):
        stale=replacement();stale['DeveloperCertificates']=[b'other']
        with self.assertRaisesRegex(dt.DeviceError,'ambiguous signing identity'):
            dt.unknown_renewal_evidence(BUNDLE,META,[profile(),stale],SERIAL,RECORD)

    def test_changed_capabilities_rejected(self):
        changed=replacement();changed['Entitlements']['aps-environment']='development'
        with self.assertRaisesRegex(dt.DeviceError,'different capabilities'):
            dt.unknown_renewal_evidence(BUNDLE,META,[profile(),changed],SERIAL,RECORD)

    def test_missing_profiles_requires_exact_device_evidence(self):
        ent={'application-identifier':IDENTIFIER,'com.apple.developer.team-identifier':TEAM}
        self.assertEqual(dt.unknown_renewal_evidence(BUNDLE,dict(META,SignerIdentity=FINGERPRINT,Entitlements=ent),[],SERIAL,RECORD),(None,None,ent))
        for meta in (META,dict(META,SignerIdentity='F'*40,Entitlements=ent),dict(META,SignerIdentity=FINGERPRINT),dict(META,SignerIdentity=FINGERPRINT,Entitlements=ent,IsAppStoreVendable=True),dict(META,TeamIdentifier='OTHERTEAM1')):
            with self.assertRaises(dt.DeviceError):
                dt.unknown_renewal_evidence(BUNDLE,meta,[],SERIAL,RECORD)

    def test_no_fingerprint_with_live_entitlements_and_original_key(self):
        ent={'application-identifier':IDENTIFIER,'com.apple.developer.team-identifier':TEAM,'get-task-allow':True}
        key=dict(id=TEAM,identity=FINGERPRINT,name='Apple Development: Test (TESTTEAM01)')
        for signer in ('', 'Apple Development',key['name']):
            meta=dict(META,SignerIdentity=signer,Entitlements=ent)
            self.assertEqual(dt.unknown_renewal_evidence(BUNDLE,meta,[],SERIAL,RECORD,key),(None,None,ent))
        for meta in (dict(META,SignerIdentity='Apple Development: Other (TESTTEAM01)',Entitlements=ent),
                     dict(META,SignerIdentity='F'*64,Entitlements=ent),
                     dict(META,SignerIdentity=key['name']),
                     dict(META,SignerIdentity=key['name'],Entitlements=dict(ent,**{'application-identifier':'OTHER.'+BUNDLE})),
                     dict(META,Entitlements=dict(ent,**{'get-task-allow':False})),
                     dict(META,Entitlements=ent,IsAppStoreVendable=True)):
            with self.assertRaises(dt.DeviceError):
                dt.unknown_renewal_evidence(BUNDLE,meta,[],SERIAL,RECORD,key)
        with self.assertRaises(dt.DeviceError):
            dt.unknown_renewal_evidence(BUNDLE,dict(META,Entitlements=ent),[],SERIAL,RECORD,dict(key,identity='F'*40))

    async def test_targeted_lookup_merges_only_missing_fields(self):
        from types import SimpleNamespace
        proxy=SimpleNamespace(lookup=AsyncMock(return_value={BUNDLE:dict(META,CFBundleIdentifier=BUNDLE,SignerIdentity=FINGERPRINT)}))
        raw={BUNDLE:{'CFBundleVersion':'1'}}
        result=await dt.recovery_lookup(proxy,BUNDLE,raw)
        self.assertEqual(result[BUNDLE]['SignerIdentity'],FINGERPRINT)
        self.assertNotIn('SignerIdentity',raw[BUNDLE])
        options=proxy.lookup.await_args.args[0]
        self.assertEqual(options['BundleIDs'],[BUNDLE])
        self.assertIn('Entitlements',options['ReturnAttributes'])
        with self.assertRaisesRegex(dt.DeviceError,'metadata changed'):
            await dt.recovery_lookup(proxy,BUNDLE,{BUNDLE:dict(META,SignerIdentity='F'*40)})
        proxy.lookup.side_effect=PermissionError('unavailable')
        self.assertIs(await dt.recovery_lookup(proxy,BUNDLE,raw),raw)

    async def test_only_manual_single_uses_recovery(self):
        row=dict(bundleID=BUNDLE,name='Test',version='1')
        for action,auto in [('renew',False),('renew',True),('renew-all',False)]:
            args=argparse.Namespace(action=action,auto_renew=auto,bundle=BUNDLE,renew_bundle=[BUNDLE],approve_provisioning=True)
            with patch.object(dt,'read_renewal_target',AsyncMock(return_value=(row,META,[]))),patch.object(dt,'recover_unknown_renewal',AsyncMock()) as recover,patch.object(dt,'emit'):
                if action=='renew' and not auto:
                    await dt.renew_apps(args,SERIAL,None,None,None,None)
                    recover.assert_awaited_once()
                else:
                    with self.assertRaisesRegex(dt.DeviceError,'manual Renew'):
                        await dt.renew_apps(args,SERIAL,None,None,None,None)
                    recover.assert_not_awaited()

    async def test_no_saved_original_no_signing(self):
        with patch.object(dt,'library_entry',return_value=None),patch.object(dt,'sign_ipa',AsyncMock()) as sign:
            with self.assertRaisesRegex(dt.DeviceError,'saved original IPA'):
                await dt.recover_unknown_renewal(BUNDLE,dict(version='1'),META,[],SERIAL,None,None,None,None)
            sign.assert_not_awaited()


class RecoveryWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from types import SimpleNamespace
        from contextlib import asynccontextmanager
        from test_managed_update import make_ipa
        self.tmp=TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.archive=make_ipa(Path(self.tmp.name)/'original.ipa',version='1',build='1',bundle=BUNDLE)
        self.record=dict(RECORD,original=BUNDLE,version='1',sha256=dt.file_digest(self.archive),allowReduced=False)
        self.ent={'application-identifier':IDENTIFIER,'com.apple.developer.team-identifier':TEAM,'get-task-allow':True}
        self.key=dict(id=TEAM,identity=FINGERPRINT,name='Apple Development: Test (TESTTEAM01)')
        self.meta=dict(META,CFBundleShortVersionString='1',CFBundleDisplayName='Demo',SignerIdentity=self.key['name'],Entitlements=self.ent)
        self.row=dict(bundleID=BUNDLE,name='Demo',version='1')
        self.current={BUNDLE:dict(self.meta)}
        self.list_devices=AsyncMock(return_value=[SimpleNamespace(serial=SERIAL,is_usb=True)])
        @asynccontextmanager
        async def lock():
            yield SimpleNamespace(udid=SERIAL,has_developer_mode=False)
        self.connect=AsyncMock(side_effect=lambda **kw:lock())
        @asynccontextmanager
        async def proxy(**kw):
            yield SimpleNamespace(get_apps=AsyncMock(side_effect=lambda **kw:self.current))
        self.proxy=proxy
        async def sign(args,serial,**kw):
            self.assertEqual(kw['preferred_identity'],FINGERPRINT)
            self.assertEqual(args.recovery_entitlements,self.ent)
            self.assertTrue(args.recovery_validator(replacement()))
            wrong=replacement();wrong['DeveloperCertificates']=[b'wrong']
            self.assertFalse(args.recovery_validator(wrong))
            return dict(bundleID=BUNDLE,name='Demo',version='1',buildVersion='1',profile=True,resources=True,signingIdentity=FINGERPRINT,signingIdentifier=IDENTIFIER)
        self.sign=AsyncMock(side_effect=sign);self.install=AsyncMock()
        for key,value in [('library_entry',lambda *a:(self.record,self.archive)),('signing_teams',AsyncMock(return_value=[self.key])),('sign_ipa',self.sign),('verified_install',self.install),('verify_installed_candidate',AsyncMock()),('remember_profile_evidence',lambda *a:None),('read_device_profiles',AsyncMock(return_value=[])),('emit',lambda *a,**kw:None)]:
            ctx=patch.object(dt,key,value);ctx.start();self.addCleanup(ctx.stop)

    async def run_recovery(self):
        await dt.recover_unknown_renewal(BUNDLE,self.row,self.meta,[],SERIAL,self.list_devices,self.connect,self.proxy,lambda _:None)

    async def test_original_key_and_live_entitlements_reach_upgrade(self):
        await self.run_recovery()
        self.sign.assert_awaited_once();self.install.assert_awaited_once()
        self.assertIs(self.install.await_args.kwargs['upgrade'],True)
        self.assertTrue(callable(self.install.await_args.kwargs['before_install']))

    async def test_changed_live_metadata_stops_before_upgrade(self):
        self.current[BUNDLE]['SignerIdentity']='Apple Development: Other'
        with self.assertRaisesRegex(dt.DeviceError,'signing evidence changed'):
            await self.run_recovery()
        self.install.assert_not_awaited()

    async def test_missing_original_key_stops_before_signing(self):
        dt.signing_teams.return_value=[]
        with self.assertRaisesRegex(dt.DeviceError,'private key is unavailable'):
            await self.run_recovery()
        self.sign.assert_not_awaited();self.install.assert_not_awaited()
