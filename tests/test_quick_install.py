"""Quick Install contracts; no real account/device access except an unsigned CI build."""
import argparse
import asyncio
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import types
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, patch
from xml.etree import ElementTree
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import device_tools as dt
from test_signing import profile, ipa, BUNDLE, TEAM, IDENTITY

SERIAL = 'DEVICE-A'
TARGET = dt.quick_bundle_id(BUNDLE, TEAM)
TEAM_ROW = dict(id=TEAM, name='Apple Development: Test', identity=IDENTITY)
IDENTITIES = f'  1) {IDENTITY} "Apple Development: Test"\n  1 valid identities found\n'


def dev_profile(bundle=TARGET, days=7, **overrides):
    p = profile(ExpirationDate=(datetime.now(timezone.utc)+timedelta(days=days)).replace(tzinfo=None), **overrides)
    p['Entitlements']['application-identifier'] = TEAM + '.' + bundle
    return p


class QuickIdentity(unittest.TestCase):
    def test_stable_generated_identifier(self):
        self.assertEqual(dt.quick_bundle_id(BUNDLE, TEAM), TARGET)
        self.assertEqual(dt.validate_bundle_id(TARGET), TARGET)
        self.assertNotEqual(TARGET, BUNDLE)
    def test_custom_target_and_clone_conflict(self):
        custom='com.example.custom'
        self.assertEqual(dt.quick_target_bundle(BUNDLE,TEAM,custom=custom),custom)
        self.assertEqual(dt.quick_target_bundle(BUNDLE,TEAM),TARGET)
        for invalid in ('com.bad.*','single','com..bad','com.bad;id'):
            with self.assertRaises(dt.DeviceError):dt.quick_target_bundle(BUNDLE,TEAM,custom=invalid)
        with self.assertRaises(dt.DeviceError):dt.quick_target_bundle(BUNDLE,TEAM,'a'*32,custom)
        with self.assertRaises(dt.DeviceError):dt.quick_requested_bundle(argparse.Namespace(bundle=BUNDLE,team=TEAM,new_copy=True,new_bundle=custom))

    def test_versions(self):
        for version in ('1','1.2','6.33.1','123'):
            self.assertEqual(dt.validated_version(version),version)
        for value in ('','1..2','1.2.3.4','v1','1;cmd','1234567890',1):
            with self.assertRaises(dt.DeviceError):dt.validated_version(value)

    def test_custom_replacement_requires_original_identity(self):
        from test_profile_renewal import profile,RAW,BUNDLE as installed_bundle,TEAM as installed_team,FINGERPRINT,SERIAL as installed_serial
        metadata=RAW[installed_bundle];candidate=dict(signingIdentifier=installed_team+'.'+installed_bundle,signingIdentity=FINGERPRINT)
        dt.ensure_custom_replacement(installed_bundle,metadata,[profile()],installed_serial,installed_team,candidate)
        with self.assertRaisesRegex(dt.DeviceError,'different or ambiguous'):
            dt.ensure_custom_replacement(installed_bundle,metadata,[profile()],installed_serial,installed_team,dict(candidate,signingIdentity='F'*40))
        with self.assertRaisesRegex(dt.DeviceError,'App Store'):
            dt.ensure_custom_replacement(installed_bundle,dict(metadata,IsAppStoreVendable=True),[profile()],installed_serial,installed_team,candidate)
        with self.assertRaisesRegex(dt.DeviceError,'unambiguous'):
            dt.ensure_custom_replacement(installed_bundle,metadata,[],installed_serial,installed_team,candidate)

    def test_managed_rename_allows_expanded_certificate_set(self):
        p=dev_profile();p['DeveloperCertificates'].append(b'additional certificate')
        meta={'ApplicationIdentifier':TEAM+'.'+TARGET,'SignerIdentity':'Apple Development: Test'}
        candidate=dict(signingIdentifier=TEAM+'.'+TARGET,signingIdentity=IDENTITY)
        dt.ensure_managed_rename_identity(TARGET,meta,[p],SERIAL,TEAM,candidate)
        with self.assertRaisesRegex(dt.DeviceError,'ambiguous'):
            dt.ensure_custom_replacement(TARGET,meta,[p],SERIAL,TEAM,candidate)

    def test_managed_rename_accepts_reported_fingerprint(self):
        p=dev_profile();p['DeveloperCertificates'].append(b'additional certificate')
        candidate=dict(signingIdentifier=TEAM+'.'+TARGET,signingIdentity=IDENTITY)
        for fp in (IDENTITY,hashlib.sha256(p['DeveloperCertificates'][0]).hexdigest()):
            dt.ensure_managed_rename_identity(TARGET,{'ApplicationIdentifier':TEAM+'.'+TARGET,'SignerIdentity':fp},[p],SERIAL,TEAM,candidate)

    def test_managed_rename_rejects_conflicting_fingerprint(self):
        p=dev_profile();other=b'additional certificate';p['DeveloperCertificates'].append(other)
        candidate=dict(signingIdentifier=TEAM+'.'+TARGET,signingIdentity=IDENTITY)
        for fp in (hashlib.sha1(other).hexdigest(), 'F'*40):
            with self.assertRaisesRegex(dt.DeviceError,'certificate|fingerprint'):
                dt.ensure_managed_rename_identity(TARGET,{'ApplicationIdentifier':TEAM+'.'+TARGET,'SignerIdentity':fp},[p],SERIAL,TEAM,candidate)

    def test_managed_rename_rejects_wrong_team_identifier_or_certificate(self):
        p=dev_profile();meta={'ApplicationIdentifier':TEAM+'.'+TARGET}
        candidate=dict(signingIdentifier=TEAM+'.'+TARGET,signingIdentity=IDENTITY)
        for team,c in [('OTHERTEAM1',candidate),(TEAM,dict(candidate,signingIdentifier='OTHERTEAM1.'+TARGET)),(TEAM,dict(candidate,signingIdentity='F'*40))]:
            with self.assertRaises(dt.DeviceError):
                dt.ensure_managed_rename_identity(TARGET,meta,[p],SERIAL,team,c)
        with self.assertRaises(dt.DeviceError):
            dt.ensure_managed_rename_identity(TARGET,dict(meta,IsAppStoreVendable=True),[p],SERIAL,TEAM,candidate)

    def test_managed_rename_accepts_compatible_older_and_newer_profiles(self):
        old=dev_profile(days=2);new=dev_profile(days=4);new['DeveloperCertificates'].append(b'additional certificate')
        meta={'ApplicationIdentifier':TEAM+'.'+TARGET}
        candidate=dict(signingIdentifier=TEAM+'.'+TARGET,signingIdentity=IDENTITY)
        dt.ensure_managed_rename_identity(TARGET,meta,[old,new],SERIAL,TEAM,candidate)
        other=dict(candidate,signingIdentity=hashlib.sha1(b'additional certificate').hexdigest().upper())
        with self.assertRaisesRegex(dt.DeviceError,'all matching profiles'):
            dt.ensure_managed_rename_identity(TARGET,meta,[old,new],SERIAL,TEAM,other)

    def test_different_app_id(self):
        self.assertNotEqual(dt.quick_bundle_id('com.example.other', TEAM), TARGET)
    def test_different_team(self):
        self.assertNotEqual(dt.quick_bundle_id(BUNDLE, 'TESTTEAM02'), TARGET)
    def test_bundle_case_is_preserved_in_hash(self):
        self.assertNotEqual(dt.quick_bundle_id(BUNDLE.upper(), TEAM), TARGET)
    def test_invalid_team(self):
        for bad in ('', None, 'x;echo hi', 'short', 'ABCDEFGHIJK'):
            with self.subTest(bad=bad),self.assertRaises(dt.DeviceError): dt.quick_bundle_id(BUNDLE, bad)
    def test_no_untrusted_bundle(self):
        with self.assertRaises(dt.DeviceError): dt.quick_bundle_id('com.app;id', TEAM)
    def test_cert_team_from_matching_public_cert(self):
        # Use stdlib PEM decoding, mock only the X.509 subject parser. Portable
        # CI has no installed USB package; packaged check imports cryptography.
        der=b'fixture-public-cert';pem=b'-----BEGIN CERTIFICATE-----\n'+base64.b64encode(der)+b'\n-----END CERTIFICATE-----\n'
        fp=hashlib.sha1(der).hexdigest().upper()
        cert=types.SimpleNamespace(subject=types.SimpleNamespace(get_attributes_for_oid=lambda _: [types.SimpleNamespace(value=TEAM)]))
        mock_x509=types.SimpleNamespace(load_der_x509_certificate=lambda _:cert)
        with patch.dict(sys.modules,{'cryptography':types.SimpleNamespace(x509=mock_x509),'cryptography.x509':mock_x509,'cryptography.x509.oid':types.SimpleNamespace(NameOID=types.SimpleNamespace(ORGANIZATIONAL_UNIT_NAME='OU'))}):
            self.assertEqual(dt.certificate_teams(f'1) {fp} "Apple Development: Test"',pem),[dict(TEAM_ROW,identity=fp)])
            self.assertEqual(dt.certificate_teams(f'1) {fp} "Apple Distribution: Test"',pem),[])
            self.assertEqual(dt.certificate_teams(IDENTITIES,pem),[])
    def test_remembered_certificate_survives_another_valid_identity(self):
        ders=[b'first certificate',b'second certificate']
        fingerprints=[hashlib.sha1(der).hexdigest().upper() for der in ders]
        preferred=max(fingerprints)
        pem=b'\n'.join(b'-----BEGIN CERTIFICATE-----\n'+base64.b64encode(der)+b'\n-----END CERTIFICATE-----' for der in ders)
        identities='\n'.join(f'{i+1}) {fp} "Apple Development: Test"' for i,fp in enumerate(fingerprints))
        cert=types.SimpleNamespace(subject=types.SimpleNamespace(get_attributes_for_oid=lambda _: [types.SimpleNamespace(value=TEAM)]))
        mock_x509=types.SimpleNamespace(load_der_x509_certificate=lambda _:cert)
        modules={'cryptography':types.SimpleNamespace(x509=mock_x509),'cryptography.x509':mock_x509,'cryptography.x509.oid':types.SimpleNamespace(NameOID=types.SimpleNamespace(ORGANIZATIONAL_UNIT_NAME='OU'))}
        with patch.dict(sys.modules,modules):
            all_keys=dt.certificate_teams(identities,pem+b'\n'+pem,all_identities=True)
            self.assertEqual([x['identity'] for x in all_keys],sorted(fingerprints))
            self.assertEqual(dt.certificate_teams(identities,pem,preferred)[0]['identity'],preferred)
            self.assertEqual(dt.certificate_teams(identities,pem)[0]['identity'],min(fingerprints))
            self.assertEqual(dt.certificate_teams(identities,pem,'A'*40)[0]['identity'],min(fingerprints))
    def test_project_is_fixed_and_shared(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);p=dt.make_provision_project(root)
            self.assertIn('PBXNativeTarget',(p/'project.pbxproj').read_text())
            scheme=ElementTree.parse(p/'xcshareddata/xcschemes/QuickProvision.xcscheme')
            self.assertEqual(scheme.find('.//BuildableReference').get('BlueprintName'),'QuickProvision')
            self.assertIn('UIApplicationMain',(root/'main.m').read_text())
    def test_provision_command(self):
        args=dt.provision_command(Path('/tmp/work'),Path('/tmp/work/QuickProvision.xcodeproj'),TARGET,TEAM,SERIAL)
        self.assertIn('platform=iOS,id='+SERIAL,args);self.assertIn('DEVELOPMENT_TEAM='+TEAM,args);self.assertIn('PRODUCT_BUNDLE_IDENTIFIER='+TARGET,args)
        self.assertIn('-allowProvisioningUpdates',args);self.assertIn('-allowProvisioningDeviceRegistration',args)
        self.assertEqual(args[-1],'build');self.assertNotIn('run',args);self.assertNotIn('install',args);self.assertNotIn('test',args)
    def test_provision_injection_rejected(self):
        with self.assertRaises(dt.DeviceError): dt.provision_command('/tmp','/tmp/p',TARGET,TEAM,'id=x;whoami')
    def test_unsigned_ci_build_never_provisions(self):
        args=dt.provision_command('/tmp','/tmp/p',TARGET)
        self.assertIn('CODE_SIGNING_ALLOWED=NO',args);self.assertNotIn('-allowProvisioningUpdates',args)
        self.assertIn('generic/platform=iOS',args)


class QuickProfiles(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name)
        self.profiles={}
        async def apple(tool,*args,**kwargs):
            if args[0]=='find-identity':return IDENTITIES.encode()
            if args[0]=='cms':return plistlib.dumps(self.profiles[Path(args[-1]).name])
            raise AssertionError((tool,args))
        self.apple=AsyncMock(side_effect=apple)
    def add(self,name,p):
        path=self.root/(name+'.mobileprovision');path.write_bytes(b'fixture');self.profiles[path.name]=p;return path
    async def find(self):
        with patch.object(dt,'apple_tool',self.apple):return await dt.matching_cached_profile(TARGET,TEAM,SERIAL,[self.root])
    async def test_select_exact_profile(self):
        self.add('old-test-project',dev_profile('com.example.IPASigner'))
        right=self.add('right',dev_profile())
        self.assertEqual(await self.find(),right)
    async def test_latest_matching_profile(self):
        self.add('older',dev_profile(days=1));right=self.add('newer',dev_profile(days=2))
        self.assertEqual(await self.find(),right)
    async def test_expired_wrong_device_and_wrong_certificate(self):
        self.add('expired',dev_profile(days=-1));self.add('wrong-device',dev_profile(ProvisionedDevices=['DEVICE-B']));self.add('wrong-cert',dev_profile(DeveloperCertificates=[b'wrong']))
        self.assertIsNone(await self.find())
    async def test_exact_preferred_to_wildcard(self):
        self.add('wildcard',dev_profile('*',days=5));right=self.add('exact',dev_profile(days=2))
        self.assertEqual(await self.find(),right)
    async def test_cached_profile_avoids_xcode(self):
        right=self.add('right',dev_profile())
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=right)),patch.object(dt,'apple_tool',self.apple),patch.object(dt,'emit'):
            self.assertEqual(await dt.get_quick_profile(self.root,TARGET,TEAM,SERIAL),right)
        self.apple.assert_not_awaited()
    async def test_unavailable_team_never_provisions(self):
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[])),patch.object(dt,'apple_tool',self.apple):
            with self.assertRaisesRegex(dt.DeviceError,'valid Keychain identity'):await dt.get_quick_profile(self.root,TARGET,TEAM,SERIAL)
        self.apple.assert_not_awaited()
    async def test_new_profile_built_not_installed(self):
        output=self.root/'DerivedData/Build/Products/Debug-iphoneos/QuickProvision.app/embedded.mobileprovision'
        async def build(tool,*args,**kw):
            self.assertEqual(tool,dt.XCODEBUILD);self.assertIn('-allowProvisioningUpdates',args);self.assertEqual(args[-1],'build')
            output.parent.mkdir(parents=True);output.write_bytes(b'fixture');return b''
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',side_effect=build),patch.object(dt,'emit'):
            self.assertEqual(await dt.get_quick_profile(self.root,TARGET,TEAM,SERIAL),output)
    async def test_no_profile_after_xcode_fails_closed(self):
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',AsyncMock(return_value=b'')),patch.object(dt,'emit'):
            with self.assertRaisesRegex(dt.DeviceError,'did not produce'):await dt.get_quick_profile(self.root,TARGET,TEAM,SERIAL)


class RenameProfileFastPath(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name)
        self.base=dev_profile(days=3)
        # CMS plist dates have whole-second precision, unlike datetime.now().
        self.base['ExpirationDate']=self.base['ExpirationDate'].replace(microsecond=0)
        self.args=argparse.Namespace(team=TEAM,preferred_identity=IDENTITY,expected_identifier=TEAM+'.'+TARGET,
                                     rename_base=self.base,rename_profile_data=b'original Apple CMS')
        self.fallback=self.root/'fallback.mobileprovision';self.fallback.write_bytes(b'fallback CMS')

    async def test_live_device_profile_skips_xcode_and_cache(self):
        with patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(self.base))),patch.object(dt,'get_quick_profile',AsyncMock()) as fallback,patch.object(dt,'emit'):
            result=await dt.prepare_rename_profile(self.root,self.args,TARGET,SERIAL)
        self.assertEqual(result.read_bytes(),self.args.rename_profile_data)
        fallback.assert_not_awaited()

    async def test_expired_device_profile_uses_compatible_fallback(self):
        self.args.rename_base=dev_profile(days=-1)
        with patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(self.base))),patch.object(dt,'get_quick_profile',AsyncMock(return_value=self.fallback)) as fallback:
            self.assertEqual(await dt.prepare_rename_profile(self.root,self.args,TARGET,SERIAL),self.fallback)
        self.assertTrue(fallback.await_args.kwargs['compatible'](self.base))

    async def test_invalid_device_cms_falls_back(self):
        with patch.object(dt,'apple_tool',AsyncMock(side_effect=[dt.DeviceError('invalid CMS'),plistlib.dumps(self.base)])),patch.object(dt,'get_quick_profile',AsyncMock(return_value=self.fallback)) as fallback:
            self.assertEqual(await dt.prepare_rename_profile(self.root,self.args,TARGET,SERIAL),self.fallback)
        fallback.assert_awaited_once()

    async def test_fallback_cannot_shorten_expiry_or_change_grants(self):
        shorter=dev_profile(days=1)
        altered=dev_profile(days=5);altered['Entitlements']['aps-environment']='development'
        wrong=dev_profile(days=5,DeveloperCertificates=[b'wrong'])
        self.args.rename_profile_data=None
        for bad in (shorter,altered,wrong):
            with patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(bad))),patch.object(dt,'get_quick_profile',AsyncMock(return_value=self.fallback)):
                with self.assertRaisesRegex(dt.DeviceError,'without shortening expiry'):
                    await dt.prepare_rename_profile(self.root,self.args,TARGET,SERIAL)

    async def test_raw_device_profile_bytes_are_preserved(self):
        class Service:
            def __init__(self,lockdown):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def copy_all(self):
                return [types.SimpleNamespace(plist=dict(self_base,UUID='valid'),buf=b'CMS'),
                        types.SimpleNamespace(plist=dict(self_base,UUID='duplicate'),buf=b'one'),
                        types.SimpleNamespace(plist=dict(self_base,UUID='duplicate'),buf=b'two')]
        self_base=self.base;blobs={}
        with patch.dict(sys.modules,{'pymobiledevice3.services.misagent':types.SimpleNamespace(MisagentService=Service)}):
            self.assertEqual(len(await dt.read_device_profiles(None,blobs)),3)
        self.assertEqual(blobs,{'valid':b'CMS'})


class QuickFlow(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name)
        self.source=ipa(self.root/'original.ipa');self.before=self.source.read_bytes()
        self.args=argparse.Namespace(path=str(self.source),bundle=BUNDLE,team=TEAM,approve_provisioning=True,allow_reduced=False)
        self.devices=AsyncMock(return_value=[types.SimpleNamespace(serial=SERIAL,is_usb=True)])
        class Lock:
            udid=SERIAL
            async def __aenter__(self): return self
            async def __aexit__(self,*args): pass
        self.connect=AsyncMock(return_value=Lock())
        self.verify=AsyncMock();self.sign=AsyncMock(side_effect=self.fake_sign)
        self.out=None
        class EmptyProxy:
            def __init__(self,**kw):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def get_apps(self,**kw):return {}
        module=patch.dict(sys.modules,{'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=EmptyProxy)})
        module.start();self.addCleanup(module.stop)
        for name,value in [('sign_ipa',self.sign),('verified_install',self.verify),('verify_installed_candidate',AsyncMock()),('emit',lambda *a,**kw:None)]:
            context=patch.object(dt,name,value);context.start();self.addCleanup(context.stop)
        context=patch.object(dt.sys,'platform','darwin');context.start();self.addCleanup(context.stop)
    async def fake_sign(self,args,serial,**kwargs):
        self.assertEqual(args.new_bundle,TARGET);self.assertEqual(kwargs['required_team'],TEAM);self.assertFalse(kwargs['report'])
        self.assertFalse(args.allow_reduced);self.out=Path(args.output);self.out.write_bytes(b'signed fixture')
        return dict(bundleID=TARGET,profile=True,resources=True,size=self.out.stat().st_size)
    async def run_quick(self):await dt.quick_install(self.args,SERIAL,self.devices,self.connect,lambda _:None)
    async def test_sign_then_verified_install(self):
        await self.run_quick();self.sign.assert_awaited_once();self.verify.assert_awaited_once();self.connect.assert_awaited_once()
        self.assertEqual(self.verify.await_args.args[1],self.out);self.assertTrue(self.verify.await_args.args[3]);self.assertEqual(self.verify.await_args.args[4],SERIAL)
        self.assertFalse(self.out.exists());self.assertEqual(self.source.read_bytes(),self.before)
    async def test_version_options_passed_to_sign_and_verified(self):
        self.args.version_override='6.33.1';self.args.build_override='123'
        async def fake_sign(args,serial,**kwargs):
            candidate=await self.fake_sign(args,serial,**kwargs)
            self.assertEqual(args.version_override,'6.33.1');self.assertEqual(args.build_override,'123')
            return dict(candidate,version='6.33.1',buildVersion='123')
        self.sign.side_effect=fake_sign
        await self.run_quick()
        self.verify.assert_awaited_once()
    async def test_custom_bundle_flow_checks_existing_identity_before_install(self):
        custom='com.example.custom'
        self.args.new_bundle=custom
        self.args.version_override='6.33.1'
        async def fake_sign(args,serial,**kwargs):
            self.assertEqual(args.new_bundle,custom)
            self.assertEqual(args.version_override,'6.33.1')
            self.out=Path(args.output);self.out.write_bytes(b'signed fixture')
            return dict(bundleID=custom,profile=True,resources=True,size=self.out.stat().st_size,
                        version='6.33.1',signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+custom)
        self.sign.side_effect=fake_sign
        class Proxy:
            def __init__(self,**kwargs):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def get_apps(self,**kwargs):return {custom:{'ApplicationIdentifier':TEAM+'.'+custom}}
        modules={'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=Proxy)}
        with patch.dict(sys.modules,modules),patch.object(dt,'read_device_profiles',AsyncMock(return_value=[])):
            with self.assertRaisesRegex(dt.DeviceError,'unambiguous'):await self.run_quick()
            self.verify.assert_not_awaited()
        with patch.dict(sys.modules,modules),patch.object(dt,'read_device_profiles',AsyncMock(return_value=[dev_profile(custom)])):
            await self.run_quick()
            self.verify.assert_awaited_once()
        self.assertEqual(self.source.read_bytes(),self.before)

    async def test_managed_rename_rechecks_identity_and_build_before_install(self):
        self.args.new_bundle=TARGET;self.args.require_existing=True
        self.args.expected_version='1';self.args.expected_build='2'
        self.args.expected_identifier=TEAM+'.'+TARGET;self.args.preferred_identity=IDENTITY
        self.args.display_name='Renamed'
        async def fake_sign(args,serial,**kwargs):
            result=await self.fake_sign(args,serial,**kwargs)
            return dict(result,version='1',buildVersion='2',name='Renamed',signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+TARGET)
        self.sign.side_effect=fake_sign
        meta={'ApplicationIdentifier':TEAM+'.'+TARGET,'CFBundleShortVersionString':'1','CFBundleVersion':'2'}
        class Proxy:
            def __init__(self,**kwargs):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def get_apps(self,**kwargs):return {TARGET:meta}
        p=dev_profile();p['DeveloperCertificates'].append(b'extra certificate')
        modules={'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=Proxy)}
        with patch.dict(sys.modules,modules),patch.object(dt,'read_device_profiles',AsyncMock(return_value=[p])),patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])):
            await self.run_quick()
            self.verify.assert_awaited_once()
            self.verify.reset_mock()
            meta['CFBundleVersion']='3'
            with self.assertRaisesRegex(dt.DeviceError,'build changed'):await self.run_quick()
            self.verify.assert_not_awaited()
            meta['CFBundleVersion']='2'
            meta['SignerIdentity']=hashlib.sha1(b'extra certificate').hexdigest()
            with self.assertRaisesRegex(dt.DeviceError,'different signing certificate'):await self.run_quick()
            self.verify.assert_not_awaited()

    async def test_rename_profile_rechecked_against_fresh_device_before_install(self):
        self.args.new_bundle=TARGET;self.args.require_existing=True
        self.args.expected_version='1';self.args.expected_build='2'
        self.args.expected_identifier=TEAM+'.'+TARGET;self.args.preferred_identity=IDENTITY
        self.args.display_name='Renamed'
        self.args.rename_base=dev_profile(days=3)
        self.args.rename_profile_data=b'CMS'
        meta={'ApplicationIdentifier':TEAM+'.'+TARGET,'CFBundleShortVersionString':'1','CFBundleVersion':'2'}
        current=self.args.rename_base
        async def fake_sign(args,serial,**kwargs):
            self.assertEqual(args.rename_base,self.args.rename_base)
            result=await self.fake_sign(args,serial,**kwargs)
            return dict(result,version='1',buildVersion='2',name='Renamed',signingIdentity=IDENTITY,
                        signingIdentifier=TEAM+'.'+TARGET,renameProfile=self.args.rename_base)
        self.sign.side_effect=fake_sign
        class Proxy:
            def __init__(self,**kwargs):pass
            async def __aenter__(self):return self
            async def __aexit__(self,*args):pass
            async def get_apps(self,**kwargs):return {TARGET:meta}
        modules={'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=Proxy)}
        with patch.dict(sys.modules,modules),patch.object(dt,'read_device_profiles',AsyncMock(side_effect=[[current],[dev_profile(days=5)]])),patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])),patch.object(dt,'prepare_rename_profile',AsyncMock(return_value=self.root/'profile.mobileprovision')):
            await self.run_quick()
            self.verify.assert_awaited_once()
            self.verify.reset_mock()
            with self.assertRaisesRegex(dt.DeviceError,'profile changed during preparation'):
                await self.run_quick()
            self.verify.assert_not_awaited()

    async def test_mismatched_version_never_installs(self):
        self.args.version_override='6.33.1'
        with self.assertRaisesRegex(dt.DeviceError,'expected IPA'):await self.run_quick()
        self.verify.assert_not_awaited()
    async def test_preferred_identity_is_passed_to_signing(self):
        self.args.preferred_identity=IDENTITY
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])):
            await self.run_quick()
        self.assertEqual(self.sign.await_args.kwargs['preferred_identity'],IDENTITY)
    async def test_changed_preferred_identity_no_sign_or_install(self):
        self.args.preferred_identity='A'*40
        with patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])):
            with self.assertRaisesRegex(dt.DeviceError,'identity changed'):await self.run_quick()
        self.sign.assert_not_awaited();self.verify.assert_not_awaited()
    async def test_no_confirmation_no_sign(self):
        self.args.approve_provisioning=False
        with self.assertRaisesRegex(dt.DeviceError,'Confirm'):await self.run_quick()
        self.sign.assert_not_awaited();self.verify.assert_not_awaited()
    async def test_ipa_changed_no_sign(self):
        self.args.bundle='com.other.app'
        with self.assertRaisesRegex(dt.DeviceError,'changed'):await self.run_quick()
        self.sign.assert_not_awaited();self.verify.assert_not_awaited()
    async def test_sign_failure_no_install(self):
        self.sign.side_effect=dt.DeviceError('encrypted')
        with self.assertRaisesRegex(dt.DeviceError,'encrypted'):await self.run_quick()
        self.verify.assert_not_awaited();self.connect.assert_not_awaited()
    async def test_wrong_signed_bundle_no_install(self):
        self.sign.side_effect=None;self.sign.return_value=dict(bundleID='com.other.app',profile=True,resources=True)
        with self.assertRaisesRegex(dt.DeviceError,'expected IPA'):await self.run_quick()
        self.verify.assert_not_awaited()
    async def test_device_changed_before_install(self):
        self.devices.return_value=[types.SimpleNamespace(serial='DEVICE-B',is_usb=True)]
        with self.assertRaisesRegex(dt.DeviceError,'changed'):await self.run_quick()
        self.verify.assert_not_awaited();self.connect.assert_not_awaited();self.assertFalse(self.out.exists())
    async def test_no_automatic_retry_on_install_error(self):
        self.verify.side_effect=dt.DeviceError('iOS rejected')
        with self.assertRaisesRegex(dt.DeviceError,'iOS rejected'):await self.run_quick()
        self.verify.assert_awaited_once();self.assertFalse(self.out.exists())


@unittest.skipUnless(sys.platform=='darwin' and os.environ.get('MIRROR_XCODE_SMOKE')=='1','unsigned Xcode project build runs in macOS CI')
class XcodeProjectSmoke(unittest.TestCase):
    def test_unsigned_provision_project_builds(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);project=dt.make_provision_project(root)
            subprocess.run(['/usr/bin/plutil','-lint',str(project/'project.pbxproj')],check=True,timeout=10)
            asyncio.run(dt.apple_tool(dt.XCODEBUILD,*dt.provision_command(root,project,TARGET),timeout=600))
            self.assertTrue((root/'DerivedData/Build/Products/Debug-iphoneos/QuickProvision.app/QuickProvision').is_file())
