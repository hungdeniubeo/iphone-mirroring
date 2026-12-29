import argparse
import contextlib
import copy
import io
import plistlib
import tempfile
from pathlib import Path
import sys
import types
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, patch
import device_tools as dt

SERIAL='DEVICE-A'
TEAM='TESTTEAM01'
BUNDLE='com.example.externally.signed'
IDENTIFIER=TEAM+'.'+BUNDLE
CERT=b'fixture development certificate'
FINGERPRINT=dt.hashlib.sha1(CERT).hexdigest().upper()
IDENTITIES=f'  1) {FINGERPRINT} "Apple Development: Test (TESTTEAM01)"'
NOW=datetime.now(timezone.utc)

def profile(expiry=None,uuid='11111111-1111-1111-1111-111111111111'):
    return dict(UUID=uuid,ExpirationDate=expiry or NOW+timedelta(days=3),Platform=['iOS'],
                ProvisionedDevices=[SERIAL],TeamIdentifier=[TEAM],ApplicationIdentifierPrefix=[TEAM],
                DeveloperCertificates=[CERT],Entitlements={'application-identifier':IDENTIFIER,
                'com.apple.developer.team-identifier':TEAM,'get-task-allow':True,
                'keychain-access-groups':[TEAM+'.*']})

def replacement():
    return profile(NOW+timedelta(days=7),'22222222-2222-2222-2222-222222222222')

RAW={BUNDLE:dict(CFBundleDisplayName='External',CFBundleShortVersionString='1',ApplicationIdentifier=IDENTIFIER)}

class ProfileRenewalTests(unittest.TestCase):
    def test_external_no_cache(self):
        row=dt.annotate_profile_expiry(dt.normalize_apps(RAW),RAW,[profile()],SERIAL,IDENTITIES)[0]
        self.assertTrue(row['profileRenewable'])
        self.assertTrue(row['renewable'])
        self.assertEqual(row['renewalMethod'],'profile')
        self.assertNotIn('librarySaved',row)

    def test_installed_metadata_is_not_fresh_signature_entitlement_validation(self):
        # A profile-only refresh never edits the installed binary. A wildcard
        # or extra reported entitlement must not block an equivalent profile.
        metadata=dict(RAW[BUNDLE],Entitlements={
            'application-identifier':IDENTIFIER,
            'com.apple.developer.team-identifier':TEAM,
            'keychain-access-groups':[TEAM+'.*'],
            'fixture.unrestricted.metadata':True})
        raw={BUNDLE:metadata}
        old=profile()
        row=dt.annotate_profile_expiry(dt.normalize_apps(raw),raw,[old],SERIAL,IDENTITIES)[0]
        self.assertTrue(row['profileRenewable'])
        self.assertTrue(row['renewable'])
        self.assertEqual(row['renewalMethod'],'profile')
        self.assertNotIn('librarySaved',row)
        dt.validate_profile_replacement(old,replacement(),BUNDLE,SERIAL)
        changed=replacement()
        changed['Entitlements']['fixture.unrestricted.metadata']=True
        with self.assertRaisesRegex(dt.DeviceError,'authorized capabilities'):
            dt.validate_profile_replacement(old,changed,BUNDLE,SERIAL)
        # Fresh IPA signing must remain strict.
        self.assertFalse(dt.entitlement_allowed(TEAM+'.*',TEAM+'.*'))

    def test_conflicting_reported_identity_still_rejected(self):
        for entitlements in (
            {'application-identifier':TEAM+'.com.example.other'},
            {'application-identifier':IDENTIFIER,'com.apple.developer.team-identifier':'OTHERTEAM1'}
        ):
            meta=dict(RAW[BUNDLE],Entitlements=entitlements)
            with self.assertRaises(dt.DeviceError):
                dt.direct_profile_choice(BUNDLE,meta,[profile()],SERIAL,IDENTITIES)

    def test_equivalent_profiles_use_newest(self):
        new=replacement()
        row=dt.annotate_profile_expiry(dt.normalize_apps(RAW),RAW,[profile(),new],SERIAL,IDENTITIES)[0]
        self.assertEqual(row['profileExpiry'],new['ExpirationDate'].timestamp())
        self.assertTrue(row['profileRenewable'])
        new['DeveloperCertificates']=[b'other']
        row=dt.annotate_profile_expiry(dt.normalize_apps(RAW),RAW,[profile(),new],SERIAL,IDENTITIES)[0]
        self.assertNotIn('profileExpiry',row)

    def test_added_certificates_are_compatible_and_expiry_refreshes(self):
        old=profile();new=replacement()
        new['DeveloperCertificates']=[b'additional certificate',CERT]
        dt.validate_profile_replacement(old,new,BUNDLE,SERIAL)
        # The prior profile remains on the device. Its certificate set is a
        # subset of the new one, so the date must not become Unknown.
        for profiles in ([old,new],[new,old]):
            row=dt.annotate_profile_expiry(dt.normalize_apps(RAW),RAW,profiles,SERIAL,IDENTITIES)[0]
            self.assertEqual(row['profileExpiry'],new['ExpirationDate'].timestamp())
            self.assertTrue(row['profileRenewable'])
            chosen,_,identity=dt.direct_profile_choice(BUNDLE,RAW[BUNDLE],profiles,SERIAL,IDENTITIES)
            self.assertEqual(chosen['UUID'],new['UUID'])
            self.assertEqual(identity,FINGERPRINT)

    def test_removed_certificates_require_exact_signer_evidence(self):
        old=profile();old['DeveloperCertificates']=[CERT,b'other old certificate']
        new=replacement()
        for metadata in (None,dict(RAW[BUNDLE],SignerIdentity='Apple Development: Test (TESTTEAM01)'),
                         dict(RAW[BUNDLE],SignerIdentity='F'*40)):
            with self.assertRaisesRegex(dt.DeviceError,'missing 1 of 2'):
                dt.validate_profile_replacement(old,new,BUNDLE,SERIAL,metadata)
        for fingerprint in (FINGERPRINT,dt.hashlib.sha256(CERT).hexdigest()):
            meta=dict(RAW[BUNDLE],SignerIdentity=fingerprint)
            dt.validate_profile_replacement(old,new,BUNDLE,SERIAL,meta)
            row=dt.annotate_profile_expiry(dt.normalize_apps({BUNDLE:meta}),{BUNDLE:meta},[old,new],SERIAL,IDENTITIES)[0]
            self.assertTrue(row['profileRenewable'])
            self.assertEqual(row['profileExpiry'],new['ExpirationDate'].timestamp())
        missing=dict(RAW[BUNDLE],SignerIdentity=dt.hashlib.sha1(b'other old certificate').hexdigest())
        with self.assertRaisesRegex(dt.DeviceError,'does not authorize'):
            dt.validate_profile_replacement(old,new,BUNDLE,SERIAL,missing)

    def test_same_name_or_team_does_not_authorize_different_certificate(self):
        old=profile();new=replacement()
        new['DeveloperCertificates']=[b'new but different certificate']
        with self.assertRaisesRegex(dt.DeviceError,'does not authorize'):
            dt.validate_profile_replacement(old,new,BUNDLE,SERIAL,dict(RAW[BUNDLE],SignerIdentity='Apple Development: Test (TESTTEAM01)'))
        self.assertIsNone(dt.latest_matching_profile([old,new],BUNDLE,SERIAL,RAW[BUNDLE]))

    def test_missing_identity_store_and_extensions(self):
        for meta,identities in [(RAW[BUNDLE],''),(dict(RAW[BUNDLE],PlugIns=['extension']),IDENTITIES),
                                 (dict(RAW[BUNDLE],IsAppStoreVendable=True),IDENTITIES)]:
            with self.assertRaises(dt.DeviceError):dt.direct_profile_choice(BUNDLE,meta,[profile()],SERIAL,identities)

    def test_only_newer_exact_family(self):
        old=profile();dt.validate_profile_replacement(old,replacement(),BUNDLE,SERIAL)
        for key,value in [('DeveloperCertificates',[b'other']),('ProvisionedDevices',['OTHER']),
                          ('ExpirationDate',old['ExpirationDate']),('UUID',old['UUID']),
                          ('Entitlements',dict(old['Entitlements'],**{'aps-environment':'development'}))]:
            changed=replacement();changed[key]=value
            with self.subTest(key=key),self.assertRaises(dt.DeviceError):
                dt.validate_profile_replacement(old,changed,BUNDLE,SERIAL)
        expired=profile(NOW-timedelta(days=1))
        dt.validate_profile_replacement(expired,replacement(),BUNDLE,SERIAL)


class KeylessProfileRefreshTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup)
        self.home=Path(tmp.name)
        self.downloads=self.home/'Downloads';self.downloads.mkdir()
        self.old=profile();self.new=replacement()
        self.meta=dict(RAW[BUNDLE],Entitlements=dict(self.old['Entitlements']))
        self.source=self.downloads/'refresh.mobileprovision'
        self.source.write_bytes(b'new-Apple-profile-CMS')
        async def apple(tool,*args,**kwargs):
            self.assertEqual(tool,dt.SECURITY)
            self.assertEqual(args[:2],('cms','-D'))
            self.assertEqual(Path(args[-1]).read_bytes(),b'new-Apple-profile-CMS')
            return plistlib.dumps(self.new)
        self.enterContext(patch.object(Path,'home',return_value=self.home))
        self.enterContext(patch.object(dt,'apple_tool',AsyncMock(side_effect=apple)))
        self.enterContext(patch.object(dt,'get_quick_profile',AsyncMock(side_effect=AssertionError('no Xcode provisioning'))))
        self.enterContext(patch.object(dt,'emit'))

    async def test_downloaded_profile_works_without_identity_or_ipa(self):
        data,new=await dt.prepare_profile_refresh(self.old,TEAM,None,BUNDLE,SERIAL,metadata=self.meta)
        self.assertEqual(data,b'new-Apple-profile-CMS')
        self.assertEqual(new['UUID'],self.new['UUID'])
        self.assertEqual(new['Entitlements'],self.old['Entitlements'])
        dt.get_quick_profile.assert_not_awaited()

    async def test_changed_issuer_device_grants_or_expiry_not_accepted(self):
        for changed in [dict(DeveloperCertificates=[b'unrelated certificate']),
                        dict(ProvisionedDevices=['OTHER']),
                        dict(Entitlements=dict(self.old['Entitlements'],**{'keychain-access-groups':['OTHER.*']})),
                        dict(ExpirationDate=self.old['ExpirationDate'])]:
            self.new=replacement();self.new.update(changed)
            with self.subTest(changed=changed),self.assertRaisesRegex(dt.DeviceError,'No newer compatible Apple profile'):
                await dt.prepare_profile_refresh(self.old,TEAM,None,BUNDLE,SERIAL,metadata=self.meta)
        dt.get_quick_profile.assert_not_awaited()

    async def test_keyless_cache_requires_explicit_compatibility(self):
        with self.assertRaisesRegex(dt.DeviceError,'requires verified'):
            await dt.matching_cached_profile(BUNDLE,TEAM,SERIAL,[self.downloads],require_identity=False)

class ProfileMutationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.old=profile();self.new=replacement()
        self.row=dict(bundleID=BUNDLE,name='External',version='1',profileExpiry=self.old['ExpirationDate'].timestamp())
        self.args=argparse.Namespace(action='renew',bundle=BUNDLE,approve_provisioning=True,auto_renew=False)
        for name,mock in [('read_renewal_target',AsyncMock(return_value=(self.row,RAW[BUNDLE],[self.old]))),
                          ('local_renewal_identities',AsyncMock(return_value=IDENTITIES)),
                          ('prepare_profile_refresh',AsyncMock(return_value=(b'profile',self.new))),
                          ('install_profile_refresh',AsyncMock()),('quick_install',AsyncMock()),
                          ('library_entry',unittest.mock.Mock(return_value=None)),('emit',unittest.mock.Mock())]:
            p=patch.object(dt,name,mock);p.start();self.addCleanup(p.stop)

    async def run_renew(self):
        await dt.renew_apps(self.args,SERIAL,None,None,None,None)

    async def test_no_ipa_needed(self):
        await self.run_renew()
        dt.install_profile_refresh.assert_awaited_once()
        # Optional history lookup does not require an IPA or change the direct path.
        dt.library_entry.assert_called_once_with(SERIAL,BUNDLE)
        dt.quick_install.assert_not_awaited()

    async def test_missing_key_uses_profile_only_cache_not_ipa(self):
        dt.local_renewal_identities.return_value=''
        self.args.profile_only=True;self.args.app_version='1';self.args.source_build='23'
        dt.read_renewal_target.return_value=(self.row,dict(RAW[BUNDLE],CFBundleVersion='23'),[self.old])
        await self.run_renew()
        self.assertIsNone(dt.prepare_profile_refresh.await_args.args[2])
        dt.install_profile_refresh.assert_awaited_once()
        dt.quick_install.assert_not_awaited()

    async def test_keyless_missing_profile_does_not_install_ipa(self):
        dt.local_renewal_identities.return_value=''
        self.args.profile_only=False
        dt.prepare_profile_refresh.side_effect=dt.DeviceError('No newer compatible Apple profile')
        with self.assertRaisesRegex(dt.DeviceError,'No IPA was installed'):await self.run_renew()
        dt.install_profile_refresh.assert_not_awaited()
        dt.quick_install.assert_not_awaited()

    async def test_no_fallback_after_write_or_ack_error(self):
        dt.install_profile_refresh.side_effect=ConnectionError('readback interrupted')
        with self.assertRaises(dt.DeviceError):await self.run_renew()
        dt.library_entry.assert_not_called()
        dt.quick_install.assert_not_awaited()

    async def test_preflight_failure_explained(self):
        dt.prepare_profile_refresh.side_effect=dt.DeviceError('no newer profile')
        with self.assertRaisesRegex(dt.DeviceError,'no newer profile'):await self.run_renew()
        dt.install_profile_refresh.assert_not_awaited()
        dt.quick_install.assert_not_awaited()

    async def test_auth_failure_never_uses_ipa_fallback(self):
        dt.prepare_profile_refresh.side_effect=dt.XcodeAccountRequired('login rejected')
        with self.assertRaisesRegex(dt.XcodeAccountRequired,'login rejected'):
            await self.run_renew()
        dt.library_entry.assert_not_called()
        dt.quick_install.assert_not_awaited()
        dt.install_profile_refresh.assert_not_awaited()

    async def test_repair_request_preserves_error_code_without_mutation(self):
        dt.prepare_profile_refresh.side_effect=dt.ProfileFolderRepairRequired('misplaced archive')
        with self.assertRaises(dt.ProfileFolderRepairRequired):
            await self.run_renew()
        dt.library_entry.assert_not_called()
        dt.quick_install.assert_not_awaited()
        dt.install_profile_refresh.assert_not_awaited()

    async def test_unchanged_expiry_does_not_mutate_or_fallback(self):
        dt.prepare_profile_refresh.side_effect=dt.ProfileNotExtended('expiry remains unchanged')
        with self.assertRaisesRegex(dt.ProfileNotExtended,'expiry remains unchanged'):
            await self.run_renew()
        dt.library_entry.assert_not_called()
        dt.quick_install.assert_not_awaited()
        dt.install_profile_refresh.assert_not_awaited()

    async def test_managed_fallback_preserves_custom_metadata(self):
        import pathlib,tempfile
        from unittest.mock import Mock
        self.row['version']='6.33.1'
        dt.prepare_profile_refresh.side_effect=dt.DeviceError('no direct profile')
        with tempfile.TemporaryDirectory() as directory:
            path=pathlib.Path(directory)/'fixture.ipa';path.write_bytes(b'original')
            record=dict(original='com.example.original',team=TEAM,identity=FINGERPRINT,
                        identifier=IDENTIFIER,version='6.33.1',sha256=dt.file_digest(path),allowReduced=False,
                        customBundle=BUNDLE,versionOverride='6.33.1',buildOverride='123',displayName='Renamed')
            dt.library_entry.return_value=(record,path)
            await self.run_renew()
        dt.install_profile_refresh.assert_not_awaited()
        dt.quick_install.assert_awaited_once()
        options=dt.quick_install.await_args.args[0]
        self.assertEqual(options.new_bundle,BUNDLE)
        self.assertEqual(options.version_override,'6.33.1')
        self.assertEqual(options.build_override,'123')
        self.assertEqual(options.display_name,'Renamed')
        self.assertTrue(options.cached_only)

    async def test_per_app_history_event_follows_verified_readback(self):
        await self.run_renew()
        dt.emit.assert_any_call('renewal-readback', installedBundle=BUNDLE,
            previousExpiry=self.row['profileExpiry'], renewedExpiry=self.new['ExpirationDate'].timestamp())

    async def test_no_history_success_after_unverified_readback(self):
        dt.install_profile_refresh.side_effect=ConnectionError('readback interrupted')
        with self.assertRaises(dt.DeviceError):await self.run_renew()
        self.assertFalse(any(call.args[0]=='renewal-readback' for call in dt.emit.call_args_list))

    async def test_configurable_auto_window(self):
        # A 48-hour profile is not eligible under the default 24-hour policy.
        self.row['profileExpiry']=datetime.now(timezone.utc).timestamp()+36*3600
        self.args.auto_renew=True
        with self.assertRaisesRegex(dt.DeviceError,'no longer due'):await self.run_renew()
        dt.prepare_profile_refresh.assert_not_awaited()
        self.args.auto_renew_hours=48
        await self.run_renew()
        dt.prepare_profile_refresh.assert_awaited_once()

    def test_auto_policy_and_history_validation(self):
        now=2000000000
        self.assertTrue(dt.auto_renew_due(now+48*3600,48,now))
        self.assertFalse(dt.auto_renew_due(now+48*3600+1,48,now))
        self.assertFalse(dt.auto_renew_due(now+1,100,now))
        self.assertFalse(dt.auto_renew_due(float('nan'),24,now))
        dt.emit.reset_mock()
        dt.emit_renewal_readback(BUNDLE,now,now)
        dt.emit_renewal_readback(BUNDLE,now,float('nan'))
        dt.emit.assert_not_called()
        dt.emit_renewal_readback(BUNDLE,None,now+3600)
        dt.emit.assert_called_once_with('renewal-readback',installedBundle=BUNDLE,previousExpiry=None,renewedExpiry=now+3600)

    async def test_auto_not_due(self):
        self.args.auto_renew=True
        with self.assertRaisesRegex(dt.DeviceError,'no longer due'):await self.run_renew()
        dt.prepare_profile_refresh.assert_not_awaited()

class ServiceTests(unittest.IsolatedAsyncioTestCase):
    async def test_profile_install_readback_no_removal(self):
        old=profile();new=replacement()
        # Exercise actual profile installation/readback with expanded certs.
        new['DeveloperCertificates']=[CERT,b'additional development certificate']
        lock=types.SimpleNamespace(udid=SERIAL,has_developer_mode=False)
        @contextlib.asynccontextmanager
        async def connection():yield lock
        connect=AsyncMock(side_effect=lambda **kw:connection())
        @contextlib.asynccontextmanager
        async def proxy(lockdown):yield types.SimpleNamespace(get_apps=AsyncMock(return_value=RAW))
        install=AsyncMock(return_value={'Status':0})
        remove=AsyncMock()
        @contextlib.asynccontextmanager
        async def misagent(lockdown):yield types.SimpleNamespace(install=install,remove=remove)
        module=types.SimpleNamespace(MisagentService=misagent)
        listing=AsyncMock(return_value=[types.SimpleNamespace(serial=SERIAL,is_usb=True)])
        with patch.dict(sys.modules,{'pymobiledevice3.services.misagent':module}),patch.object(dt,'read_device_profiles',AsyncMock(side_effect=[[old],[old,new]])),patch.object(dt,'local_renewal_identities',AsyncMock(side_effect=AssertionError('profile-only write must not read private keys'))),patch.object(dt,'emit'):
            await dt.install_profile_refresh(SERIAL,BUNDLE,'1',old,b'new-profile',new,listing,connect,proxy)
        self.assertEqual(install.await_args.args[0].getvalue(),b'new-profile')
        remove.assert_not_awaited()
        row=dt.annotate_profile_expiry(dt.normalize_apps(RAW),RAW,[old,new],SERIAL,IDENTITIES)[0]
        self.assertEqual(row['profileExpiry'],new['ExpirationDate'].timestamp())
        self.assertTrue(row['profileRenewable'])
