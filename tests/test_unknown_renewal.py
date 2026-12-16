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
