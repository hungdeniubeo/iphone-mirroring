"""Portable tests of signing policy and workflow; Apple tools and USB are mocked."""
import argparse
import hashlib
import pathlib
import plistlib
import stat
import struct
import tempfile
import sys
import unittest
import zipfile
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import device_tools as dt

NOW = datetime(2026, 11, 30, tzinfo=timezone.utc)
TEAM = 'TESTTEAM01'
BUNDLE = 'com.example.demo'
IDENTIFIER = TEAM + '.' + BUNDLE
CERTIFICATE = b'fake cert bytes for test only'
IDENTITY = hashlib.sha1(CERTIFICATE).hexdigest().upper()


def profile(**overrides):
    value = dict(ExpirationDate=(NOW + timedelta(days=7)).replace(tzinfo=None), Platform=['iOS'],
                 ProvisionedDevices=['DEVICE-A'], TeamIdentifier=[TEAM], ApplicationIdentifierPrefix=[TEAM],
                 Entitlements={'application-identifier': IDENTIFIER, 'com.apple.developer.team-identifier': TEAM,
                               'get-task-allow': True, 'keychain-access-groups': [TEAM + '.*']},
                 DeveloperCertificates=[CERTIFICATE])
    value.update(overrides)
    return value


def macho(cryptid=0):
    return struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, 2, 1, 24, 0, 0) + struct.pack('<6I', 0x2c, 24, 0, 0, cryptid, 0)


def ipa(path, *, binary=None, extras=()):
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('Payload/Demo.app/Info.plist', plistlib.dumps({'CFBundleIdentifier':BUNDLE,'CFBundleExecutable':'Demo','CFBundleName':'Demo'}))
        z.writestr('Payload/Demo.app/Demo', macho() if binary is None else binary)
        for name, data in extras:
            z.writestr(name, data)
    return path


class ProfilePolicy(unittest.TestCase):
    def check(self, value, bundle=BUNDLE, serial='DEVICE-A'):
        return dt.signing_profile(value, bundle, serial, NOW)
    def test_matching_profile(self):
        identifier, team, grants, certs = self.check(profile(), serial='device-a')
        self.assertEqual((identifier, team, certs), (IDENTIFIER, TEAM, {IDENTITY}))
        self.assertTrue(grants['get-task-allow'])
    def test_wildcard_matches(self):
        p=profile();p['Entitlements']['application-identifier']=TEAM+'.*'
        self.assertEqual(self.check(p,bundle='com.example.new')[0],TEAM+'.com.example.new')
    def test_wrong_bundle(self):
        with self.assertRaisesRegex(dt.DeviceError,'bundle ID'): self.check(profile(),bundle='com.other.app')
    def test_wrong_device(self):
        with self.assertRaisesRegex(dt.DeviceError,'connected iPhone'): self.check(profile(),serial='DEVICE-B')
    def test_expired(self):
        with self.assertRaisesRegex(dt.DeviceError,'expired'): self.check(profile(ExpirationDate=NOW.replace(tzinfo=None)))
    def test_distribution_rejected(self):
        p=profile();p['Entitlements']['get-task-allow']=False
        with self.assertRaisesRegex(dt.DeviceError,'development profile'): self.check(p)
    def test_macos_profile_rejected(self):
        with self.assertRaisesRegex(dt.DeviceError,'iOS development'): self.check(profile(Platform=['OSX']))
    def test_no_certificate(self):
        with self.assertRaisesRegex(dt.DeviceError,'certificate'): self.check(profile(DeveloperCertificates=[]))
    def test_wrong_team(self):
        with self.assertRaisesRegex(dt.DeviceError,'team'): self.check(profile(TeamIdentifier=['OTHER']))
    def test_wrong_prefix(self):
        with self.assertRaisesRegex(dt.DeviceError,'prefix'): self.check(profile(ApplicationIdentifierPrefix=['OTHER']))
    def test_identity_matches_profile(self):
        self.assertEqual(dt.select_signing_identity(f'  1) {IDENTITY} "Apple Development: Test (TESTTEAM01)"\n  1 valid identities found', {IDENTITY}), IDENTITY)
    def test_identity_wrong_certificate(self):
        with self.assertRaisesRegex(dt.DeviceError,'No matching'): dt.select_signing_identity(f'  1) {IDENTITY} "Apple Development: Test"', {'A'*40})
    def test_distribution_identity_rejected(self):
        with self.assertRaisesRegex(dt.DeviceError,'No matching'): dt.select_signing_identity(f'  1) {IDENTITY} "Apple Distribution: Test"', {IDENTITY})
    def test_original_entitlements_preserved_only_when_authorized(self):
        grants=profile()['Entitlements'];original={'application-identifier':'OLD.com.example.demo','com.apple.developer.team-identifier':'OLD','keychain-access-groups':['OLD.com.example.demo'],'get-task-allow':True}
        out, dropped=dt.make_entitlements(original,IDENTIFIER,TEAM,grants)
        self.assertEqual(out,{'application-identifier':IDENTIFIER,'com.apple.developer.team-identifier':TEAM,'keychain-access-groups':[IDENTIFIER],'get-task-allow':True});self.assertEqual(dropped,[])
    def test_no_extra_capabilities_granted(self):
        out,_=dt.make_entitlements({},IDENTIFIER,TEAM,profile()['Entitlements'])
        self.assertEqual(set(out),{'application-identifier','com.apple.developer.team-identifier'})
    def test_unsupported_entitlement_rejected(self):
        with self.assertRaisesRegex(dt.DeviceError,'aps-environment'):dt.make_entitlements({'aps-environment':'production'},IDENTIFIER,TEAM,profile()['Entitlements'])
    def test_explicit_reduced_mode(self):
        out,dropped=dt.make_entitlements({'aps-environment':'production'},IDENTIFIER,TEAM,profile()['Entitlements'],True)
        self.assertNotIn('aps-environment',out);self.assertEqual(dropped,['aps-environment'])
    def test_shared_keychain_denied(self):
        with self.assertRaisesRegex(dt.DeviceError,'keychain-access-groups'):dt.make_entitlements({'keychain-access-groups':['OTHER.shared']},IDENTIFIER,TEAM,profile()['Entitlements'])
    def test_wildcard_claim_not_allowed(self):
        self.assertFalse(dt.entitlement_allowed(TEAM+'.*',TEAM+'.*'))
    def test_nonmatching_types(self):
        self.assertFalse(dt.entitlement_allowed(1,True))
    def test_dictionary_subset(self):
        self.assertTrue(dt.entitlement_allowed({'a':'a'},{'a':'a','b':'b'}));self.assertFalse(dt.entitlement_allowed({'x':'a'},{'a':'a'}))


class SigningFiles(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=pathlib.Path(self.temp.name);self.source=self.root/'test.ipa';self.work=self.root/'work';self.work.mkdir()
    async def test_regular_macho(self):
        p=self.root/'exec';p.write_bytes(macho());dt.check_macho(p)
    async def test_encrypted_macho(self):
        p=self.root/'exec';p.write_bytes(macho(1))
        with self.assertRaisesRegex(dt.DeviceError,'encrypted executable'):dt.check_macho(p)
    async def test_bad_macho(self):
        p=self.root/'exec';p.write_bytes(macho()[:-1])
        with self.assertRaises(dt.DeviceError):dt.check_macho(p)
    async def test_fat_encryption(self):
        p=self.root/'exec';data=macho(1);p.write_bytes(struct.pack('>7I',0xcafebabe,1,0x100000c,0,28,len(data),0)+data)
        with self.assertRaisesRegex(dt.DeviceError,'encrypted executable'):dt.check_macho(p)
    async def test_extract_main(self):
        app,info=await dt.extract_for_signing(ipa(self.source),self.work,BUNDLE)
        self.assertEqual(info['CFBundleIdentifier'],BUNDLE);self.assertEqual(dt.code_to_sign(app,info),[])
    async def test_malformed_extension_rejected(self):
        app,info=await dt.extract_for_signing(ipa(self.source,extras=[('Payload/Demo.app/PlugIns/Ext.appex/Info.plist',b'fixture')]),self.work,BUNDLE)
        with self.assertRaisesRegex(dt.DeviceError,'Invalid embedded app or extension Info.plist'):dt.code_to_sign(app,info)
    async def test_valid_embedded_extension_signed_with_own_profile(self):
        child=BUNDLE+'.extension'
        base='Payload/Demo.app/PlugIns/Ext.appex/'
        ipa(self.source,extras=[
            (base+'Info.plist',plistlib.dumps({'CFBundleIdentifier':child,'CFBundleExecutable':'Ext'})),
            (base+'Ext',macho()),(base+'resource.txt',b'keep extension resource')])
        original=self.source.read_bytes()
        main_profile=self.root/'main.mobileprovision';main_profile.write_bytes(b'main profile')
        child_profile=self.root/'child.mobileprovision';child_profile.write_bytes(b'child profile')
        expiry=(datetime.now(timezone.utc)+timedelta(days=7)).replace(tzinfo=None)
        main_grants=profile(ExpirationDate=expiry)
        child_grants=profile(ExpirationDate=expiry)
        child_grants['Entitlements']['application-identifier']=TEAM+'.'+child
        output=self.root/'signed.ipa'
        args=argparse.Namespace(path=str(self.source),profile=str(main_profile),output=str(output),
                                new_bundle=BUNDLE,bundle=BUNDLE,allow_reduced=False)
        signed={}; order=[]
        async def apple(tool,*a,**kwargs):
            if a[0]=='cms':
                return plistlib.dumps(child_grants if pathlib.Path(a[-1]).read_bytes()==b'child profile' else main_grants)
            if a[0]=='find-identity':return f'1) {IDENTITY} "Apple Development: Test"'.encode()
            path=pathlib.Path(a[-1])
            if a[0]=='--display':
                return plistlib.dumps(signed[path]) if path in signed else b''
            if a[0]=='--force':
                signed[path]=plistlib.loads(pathlib.Path(a[a.index('--entitlements')+1]).read_bytes())
                order.append(path.name)
                (path/'_CodeSignature').mkdir()
                (path/'_CodeSignature/CodeResources').write_bytes(b'fixture signature')
                return b''
            if a[0]=='--verify':return b''
            raise AssertionError(a)
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',side_effect=apple),patch.object(dt,'emit'),patch.object(dt,'matching_cached_profile',new=AsyncMock(return_value=child_profile)) as cached:
            await dt.sign_ipa(args,'DEVICE-A')
        self.assertEqual(order,['Ext.appex','Demo.app'])
        self.assertEqual(cached.call_args.args[:3],(child,TEAM,'DEVICE-A'))
        self.assertEqual(self.source.read_bytes(),original)
        self.assertEqual(next(v for p,v in signed.items() if p.name=='Ext.appex')['application-identifier'],TEAM+'.'+child)
        with zipfile.ZipFile(output) as z:
            self.assertEqual(z.read(base+'embedded.mobileprovision'),b'child profile')
            self.assertEqual(z.read(base+'resource.txt'),b'keep extension resource')
            self.assertEqual(plistlib.loads(z.read(base+'Info.plist'))['CFBundleIdentifier'],child)
        # An unexpired child profile still cannot serve a requested renewal if
        # its expiration does not advance beyond the old main app expiry.
        args.output=str(self.root/'stale-child.ipa')
        args.renew_after=(datetime.now(timezone.utc)+timedelta(days=6)).timestamp()
        args.renew_identifier=IDENTIFIER
        child_grants['ExpirationDate']=(datetime.now(timezone.utc)+timedelta(days=5)).replace(tzinfo=None)
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',side_effect=apple),patch.object(dt,'emit'),patch.object(dt,'matching_cached_profile',new=AsyncMock(return_value=child_profile)) as cached:
            with self.assertRaisesRegex(dt.DeviceError,'Embedded profile did not extend'):
                await dt.sign_ipa(args,'DEVICE-A',preferred_identity=IDENTITY)
        self.assertEqual(cached.call_args.kwargs['newer_than'],args.renew_after)
        self.assertFalse(pathlib.Path(args.output).exists())
    async def test_symlink_rejected(self):
        link=zipfile.ZipInfo('Payload/Demo.app/link');link.create_system=3;link.external_attr=(stat.S_IFLNK|0o777)<<16
        with self.assertRaisesRegex(dt.DeviceError,'linked archive'):await dt.extract_for_signing(ipa(self.source,extras=[(link,b'/tmp/outside')]),self.work,BUNDLE)
    async def test_case_collision_rejected(self):
        with self.assertRaisesRegex(dt.DeviceError,'conflicting'):await dt.extract_for_signing(ipa(self.source,extras=[('Payload/Demo.app/demo',b'x')]),self.work,BUNDLE)
    async def test_framework_order(self):
        app,info=await dt.extract_for_signing(ipa(self.source,extras=[('Payload/Demo.app/Frameworks/F.framework/Info.plist',plistlib.dumps({'CFBundleExecutable':'F'})),('Payload/Demo.app/Frameworks/F.framework/F',macho()),('Payload/Demo.app/Frameworks/F.framework/lib.dylib',macho())]),self.work,BUNDLE)
        self.assertEqual([p.name for p in dt.code_to_sign(app,info)],['lib.dylib','F.framework'])
    async def test_unrecognized_nested_binary_rejected(self):
        app,info=await dt.extract_for_signing(ipa(self.source,extras=[('Payload/Demo.app/other',macho())]),self.work,BUNDLE)
        with self.assertRaisesRegex(dt.DeviceError,'additional executable'):dt.code_to_sign(app,info)
    async def test_mocked_signing_workflow(self):
        ipa(self.source);before=self.source.read_bytes();prov=self.root/'test.mobileprovision';prov.write_bytes(b'fake CMS profile');output=self.root/'signed.ipa'
        p=profile(ExpirationDate=(datetime.now(timezone.utc)+timedelta(days=1)).replace(tzinfo=None));args=argparse.Namespace(path=str(self.source),profile=str(prov),output=str(output),new_bundle=BUNDLE,bundle=BUNDLE,allow_reduced=False)
        args.version_override='6.33.1';args.build_override='123'
        calls=[];signed={}
        async def apple(tool,*a,**kwargs):
            calls.append((tool,a))
            if a[0]=='cms':return plistlib.dumps(p)
            if a[0]=='find-identity':return f'1) {IDENTITY} "Apple Development: Test"'.encode()
            if a[0]=='--display':return plistlib.dumps(signed) if signed else b''
            if a[0]=='--force':
                ent=pathlib.Path(a[a.index('--entitlements')+1]);signed.update(plistlib.loads(ent.read_bytes()));app=pathlib.Path(a[-1]);(app/'_CodeSignature').mkdir();(app/'_CodeSignature/CodeResources').write_bytes(b'fixture signature');return b''
            if a[0]=='--verify':return b''
            raise AssertionError(a)
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',side_effect=apple),patch.object(dt,'emit'):
            await dt.sign_ipa(args,'DEVICE-A')
        self.assertTrue(output.exists());self.assertEqual(self.source.read_bytes(),before)
        self.assertEqual(dt.inspect_ipa(output)['bundleID'],BUNDLE);self.assertTrue(dt.inspect_ipa(output)['profile']);self.assertTrue(any(a[0]=='--verify' for _,a in calls))
        with zipfile.ZipFile(output) as z:
            self.assertEqual(z.read('Payload/Demo.app/embedded.mobileprovision'),prov.read_bytes())
            info=plistlib.loads(z.read('Payload/Demo.app/Info.plist'))
            self.assertEqual(info['CFBundleShortVersionString'],'6.33.1');self.assertEqual(info['CFBundleVersion'],'123')
        self.assertEqual(dt.inspect_ipa(output)['version'],'6.33.1');self.assertEqual(dt.inspect_ipa(output)['buildVersion'],'123')
        with patch.object(dt.sys,'platform','darwin'),self.assertRaisesRegex(dt.DeviceError,'never overwritten'):
            await dt.sign_ipa(args,'DEVICE-A')
    async def test_display_name_localized(self):
        app=self.work/'Demo.app';app.mkdir()
        lang=app/'en.lproj';lang.mkdir()
        path=lang/'InfoPlist.strings'
        path.write_bytes(plistlib.dumps({'CFBundleDisplayName':'Old','Other':'Keep'}))
        info={'CFBundleIdentifier':BUNDLE}
        await dt.apply_display_name(app,info,' QA Bản thử ')
        self.assertEqual(info['CFBundleDisplayName'],'QA Bản thử')
        self.assertEqual(info['CFBundleIdentifier'],BUNDLE)
        self.assertEqual(plistlib.loads(path.read_bytes()),{'CFBundleDisplayName':'QA Bản thử','Other':'Keep'})
        for value in ('a\nb','x'*81,'😀'*61):
            with self.assertRaises(dt.DeviceError):dt.validated_display_name(value)

    async def test_unsupported_platform(self):
        with patch.object(dt.sys,'platform','linux'),self.assertRaisesRegex(dt.DeviceError,'requires macOS'):
            await dt.sign_ipa(argparse.Namespace(), 'DEVICE-A')

