import base64
import hashlib
import pathlib
import plistlib
import unittest
from unittest.mock import AsyncMock, patch
import device_tools as dt

ROOT=pathlib.Path(__file__).resolve().parents[1]
SERIAL='00008120-1234567890123456'

class Branding(unittest.TestCase):
    def test_icon_and_legacy_identity(self):
        data=base64.b64decode((ROOT/'assets/AppIcon.icns.b64').read_text())
        self.assertEqual(hashlib.sha256(data).hexdigest(),'fa9e78593004fd5b73774f60d914046e9547cbc578a6ae21db0ce124021416a0')
        self.assertEqual(data[:4],b'icns')
        info=plistlib.loads((ROOT/'Info.plist').read_bytes())
        self.assertEqual(info['CFBundleDisplayName'],'Unimirror')
        self.assertEqual(info['CFBundleIconFile'],'UnimirrorIcon')
        self.assertIn('"$res/UnimirrorIcon.icns"',(ROOT/'build.sh').read_text())
        self.assertEqual(info['CFBundleIdentifier'],'local.iphonemirror.unified')
        self.assertEqual(info['CFBundleExecutable'],'iPhoneMirrorUnified')

class Destination(unittest.IsolatedAsyncioTestCase):
    def test_exact_ios_destination_only(self):
        good='Available destinations for the scheme:\n{ platform:iOS, arch:arm64, id:'+SERIAL+', name:iPhone }'
        self.assertEqual(dt.matching_xcode_destination(good,SERIAL.lower().replace('-','')),SERIAL)
        self.assertIsNone(dt.matching_xcode_destination(good.replace('platform:iOS','platform:macOS'),SERIAL))
        self.assertIsNone(dt.matching_xcode_destination(good.replace('Available','Ineligible'),SERIAL))
        self.assertIsNone(dt.matching_xcode_destination(good.replace(SERIAL,'00008120-0000000000000000'),SERIAL))
        self.assertIsNone(dt.matching_xcode_destination(good.replace('platform:iOS','platform:iOS Simulator'),SERIAL))

    def test_xcode_27_destination_headings(self):
        compatible='Destinations compatible with the "QuickProvision" scheme:\n'
        incompatible='Destinations incompatible with the "QuickProvision" scheme:\n'
        mac='{ platform:macOS, arch:arm64e, id:00008132-0000000000000000, name:My Mac }\n'
        phone='{ platform:iOS, arch:arm64, id:'+SERIAL+', name:iPhone }\n'
        self.assertEqual(dt.matching_xcode_destination(compatible+mac+phone+incompatible+mac,SERIAL),SERIAL)
        self.assertIsNone(dt.matching_xcode_destination(compatible+mac+incompatible+phone,SERIAL))

    def test_real_error_classified(self):
        error='Details: No locator class for device extension Xcode.Device.CoreDevice DVTPlugInErrorDomain DVTCoreDeviceCore\nxcodebuild: error: Unable to find a device matching the provided destination specifier:\n{ platform:macOS, name:My Mac }'
        self.assertIs(dt.xcode_provisioning_blocker(error),dt.XcodeCoreDeviceUnavailable)
        self.assertIs(dt.xcode_provisioning_blocker('Unable to find a device matching the provided destination specifier'),dt.XcodeDestinationUnavailable)
    async def test_generic_only_for_existing_renewal(self):
        args=dt.provision_command('/tmp','/tmp/QuickProvision.xcodeproj','com.example.app','ABCDEFGHIJ',SERIAL)
        env={'DEVELOPER_DIR':'/Applications/Xcode.app/Contents/Developer'}
        with patch.object(dt,'xcode_device_preflight',AsyncMock(side_effect=dt.XcodeCoreDeviceUnavailable('broken'))),patch.object(dt,'xcode_developer_environment',AsyncMock(return_value=env)),patch.object(dt,'emit'):
            with self.assertRaises(dt.XcodeCoreDeviceUnavailable):await dt.provisioning_preflight(args,env)
            command,actual=await dt.provisioning_preflight(args,env,True)
        self.assertIn('generic/platform=iOS',command)
        self.assertNotIn('-allowProvisioningDeviceRegistration',command)
        self.assertIn('-allowProvisioningUpdates',command)
        self.assertEqual(actual,env)
        self.assertIn('platform=iOS,id='+SERIAL,args)
    async def test_no_generic_on_missing_sdk_or_setup(self):
        args=dt.provision_command('/tmp','/tmp/QuickProvision.xcodeproj','com.example.app','ABCDEFGHIJ',SERIAL)
        for kind in (dt.XcodeSetupRequired,dt.XcodeSDKUnavailable):
            with patch.object(dt,'xcode_device_preflight',AsyncMock(side_effect=kind('broken'))),patch.object(dt,'emit'):
                with self.assertRaises(kind):await dt.provisioning_preflight(args,{},True)
    async def test_exact_destination_rewritten(self):
        args=dt.provision_command('/tmp','/tmp/QuickProvision.xcodeproj','com.example.app','ABCDEFGHIJ',SERIAL)
        with patch.object(dt,'xcode_device_preflight',AsyncMock(return_value=({},SERIAL))),patch.object(dt,'emit'):
            cmd,_=await dt.provisioning_preflight(args,{})
        self.assertIn('platform=iOS,id='+SERIAL,cmd)
        self.assertIn('-allowProvisioningDeviceRegistration',cmd)


class Readback(unittest.IsolatedAsyncioTestCase):
    async def test_matches_readback_and_rejects_wrong_identity(self):
        from contextlib import asynccontextmanager
        from types import SimpleNamespace
        from test_profile_renewal import BUNDLE,TEAM,SERIAL,IDENTIFIER,FINGERPRINT,replacement
        profile=replacement()
        candidate=dict(bundleID=BUNDLE,version='1',buildVersion='2',signingIdentity=FINGERPRINT,signingIdentifier=IDENTIFIER,signingTeam=TEAM,profileEvidence=dt.issued_profile_evidence(profile))
        metadata={'CFBundleShortVersionString':'1','CFBundleVersion':'2','ApplicationIdentifier':IDENTIFIER,'TeamIdentifier':TEAM,'SignerIdentity':FINGERPRINT}
        @asynccontextmanager
        async def proxy(**kw):yield SimpleNamespace(get_apps=AsyncMock(return_value={BUNDLE:metadata}))
        with patch.object(dt,'read_device_profiles',AsyncMock(return_value=[profile])):
            await dt.verify_installed_candidate(None,proxy,candidate,SERIAL,require_profile=True)
            metadata['SignerIdentity']='F'*40
            with self.assertRaisesRegex(dt.InstallReadbackUnverified,'different signing identity'):
                await dt.verify_installed_candidate(None,proxy,candidate,SERIAL,require_profile=True)
            metadata['SignerIdentity']=FINGERPRINT
        with patch.object(dt,'read_device_profiles',AsyncMock(return_value=[])),patch.object(dt.asyncio,'sleep',AsyncMock()):
            with self.assertRaisesRegex(dt.InstallReadbackUnverified,'could not be verified'):
                await dt.verify_installed_candidate(None,proxy,candidate,SERIAL,require_profile=True)
