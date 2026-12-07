import pathlib
import plistlib
import tempfile
import unittest
import zipfile
from unittest.mock import AsyncMock,patch
import device_tools as dt
from test_profile_renewal import BUNDLE,TEAM,SERIAL,FINGERPRINT,profile,replacement

def archive(path,bundle=BUNDLE,embedded=b'profile'):
    path.parent.mkdir(parents=True,exist_ok=True)
    with zipfile.ZipFile(path,'w') as z:
        z.writestr('Payload/Test.app/Info.plist',plistlib.dumps(dict(CFBundleIdentifier=bundle,CFBundleExecutable='Test')))
        z.writestr('Payload/Test.app/Test',b'test')
        z.writestr('Payload/Test.app/embedded.mobileprovision',embedded)
    return path

class SmartRenewTests(unittest.IsolatedAsyncioTestCase):
    async def test_cache_scope_and_compatible_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);cache=home/'Library/Caches';work=home/'work';work.mkdir()
            right=archive(cache/'Sideloadly'/'a'/'right.ipa',embedded=b'right')
            wrong=archive(cache/'Sideloadly'/'wrong.ipa','com.other.app')
            stale=archive(cache/'Sideloadly'/'stale.ipa',embedded=b'stale')
            unrelated=archive(cache/'other'/'unrelated.ipa',embedded=b'right')
            (cache/'Sideloadly'/'link.ipa').symlink_to(unrelated)
            self.assertEqual(set(dt.cached_ipa_candidates(home)),{right,wrong,stale})
            old=profile();new=replacement()
            def compatible(p):
                try:dt.validate_profile_replacement(old,p,BUNDLE,SERIAL);return True
                except dt.DeviceError:return False
            async def apple(tool,*args,**kwargs):
                p=pathlib.Path(args[-1])
                return plistlib.dumps(new if p.read_bytes()==b'right' else old)
            # Python plistlib expects naive UTC datetimes on older runtimes.
            new['ExpirationDate']=new['ExpirationDate'].replace(tzinfo=None)
            old['ExpirationDate']=old['ExpirationDate'].replace(tzinfo=None)
            with patch.object(dt,'apple_tool',side_effect=apple),patch.object(dt,'emit'):
                found=await dt.cached_archive_profile(work,BUNDLE,compatible,home)
            self.assertEqual(found.read_bytes(),b'right')

    async def test_repair_only_ipa_preserves_bytes_and_profiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);root=dt.profile_directories(home)[0]
            src=archive(root/'misplaced.ipa');contents=src.read_bytes()
            keep=root/'keep.mobileprovision';keep.write_bytes(b'old profile')
            bad=root/'bad.ipa';bad.write_bytes(b'not a zip')
            alias=root/'link.ipa';alias.symlink_to(src)
            with patch.object(dt,'emit'):
                moved=dt.repair_misplaced_ipas(home)
            self.assertEqual(len(moved),1)
            self.assertFalse(src.exists())
            self.assertEqual(moved[0].name,'misplaced.ipa')
            self.assertEqual(moved[0].read_bytes(),contents)
            self.assertEqual(keep.read_bytes(),b'old profile')
            self.assertTrue(bad.exists());self.assertTrue(alias.is_symlink())
            self.assertEqual(dt.repair_misplaced_ipas(home),[])

    async def test_failed_build_can_recover_new_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            work=pathlib.Path(tmp);cached=work/'new.mobileprovision';cached.write_bytes(b'new')
            with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(side_effect=[None,cached])) as lookup,patch.object(dt,'apple_tool',AsyncMock(side_effect=dt.DeviceError('build failed'))) as build,patch.object(dt,'emit'):
                result=await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=1)
            self.assertEqual(result,cached);self.assertEqual(lookup.await_count,2);build.assert_awaited_once()

    async def test_rejected_login_does_not_prompt_for_folder_or_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            work=pathlib.Path(tmp)
            with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',AsyncMock(side_effect=dt.XcodeAccountRequired('login rejected'))) as build,patch.object(dt,'misplaced_ipas') as misplaced,patch.object(dt,'emit'):
                with self.assertRaises(dt.XcodeAccountRequired):
                    await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=1)
                build.assert_awaited_once();misplaced.assert_not_called()

    async def test_explicit_bundle_rejection_beats_consequent_missing_profile(self):
        msg='error: Failed Registering Bundle Identifier: The app identifier "com.LobbyWorks.hungden" cannot be registered to your development team because it is not available. Change your bundle identifier to a unique string to try again.'
        subsequent="error: No profiles for 'com.LobbyWorks.hungden' were found"
        self.assertIs(dt.xcode_provisioning_blocker(msg+'\n'+subsequent),dt.BundleIDUnavailable)
        self.assertIsNone(dt.xcode_provisioning_blocker(subsequent))
        lines=msg+'\n'+'\n'.join('error: later diagnostic '+str(n) for n in range(60))
        self.assertIn('Failed Registering Bundle Identifier',dt.xcode_failure_detail('',lines))
        self.assertIs(dt.xcode_provisioning_blocker('The maximum number of App IDs has been reached.\n'+msg),dt.AppIDLimitReached)
        self.assertIs(dt.xcode_provisioning_blocker('No accounts are configured.\n'+msg),dt.XcodeAccountRequired)

    async def test_explicit_provisioning_blockers_preserved_without_repair(self):
        for error_type in (dt.BundleIDUnavailable,dt.AppIDLimitReached):
            with tempfile.TemporaryDirectory() as tmp:
                work=pathlib.Path(tmp)
                with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',AsyncMock(side_effect=error_type('Apple rejected request'))) as build,patch.object(dt,'misplaced_ipas') as misplaced,patch.object(dt,'emit'):
                    with self.assertRaises(error_type):
                        await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=1)
                    build.assert_awaited_once();misplaced.assert_not_called()

    async def test_rejected_login_can_recover_new_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            work=pathlib.Path(tmp);cached=work/'new.mobileprovision';cached.write_bytes(b'new')
            with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(side_effect=[None,cached])),patch.object(dt,'apple_tool',AsyncMock(side_effect=dt.XcodeAccountRequired('login rejected'))),patch.object(dt,'emit'):
                self.assertEqual(await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=1),cached)

    async def test_login_error_is_detected_before_truncation(self):
        msg="Unable to log in with account 'user@example.invalid'. The login details for account 'user@example.invalid' were rejected."
        self.assertTrue(dt.xcode_account_rejected(msg+"\n"+("error: no profiles found\n"*100)))
        self.assertFalse(dt.xcode_account_rejected("error: No profiles for 'com.example' were found"))
        self.assertFalse(dt.xcode_account_rejected("No provisioning profile provider found for profile bad.ipa"))

    async def test_repair_only_offered_after_failed_provisioning(self):
        with tempfile.TemporaryDirectory() as tmp:
            work=pathlib.Path(tmp)
            with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',AsyncMock(side_effect=dt.DeviceError('build failed'))),patch.object(dt,'misplaced_ipas',return_value=[work/'bad.ipa']),patch.object(dt,'repair_misplaced_ipas') as move,patch.object(dt,'emit'):
                with self.assertRaises(dt.ProfileFolderRepairRequired):
                    await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=1)
                move.assert_not_called()

    async def test_fresh_request_parks_exact_old_profile_only_and_restores(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);work=home/'work';work.mkdir()
            root=dt.profile_directories(home)[0];root.mkdir(parents=True)
            old=profile();new=replacement()
            old_path=root/'old.mobileprovision';old_path.write_bytes(b'old')
            new_path=root/'new.mobileprovision';new_path.write_bytes(b'new')
            other=root/'other.mobileprovision';other.write_bytes(b'other')
            alias=root/'alias.mobileprovision';alias.symlink_to(old_path)
            foreign=profile();foreign['Entitlements']['application-identifier']=TEAM+'.com.other'
            wildcard=profile();wildcard['Entitlements']['application-identifier']=TEAM+'.*'
            wild=root/'wild.mobileprovision';wild.write_bytes(b'wild')
            all_profiles={b'old':old,b'new':new,b'other':foreign,b'wild':wildcard}
            async def decode(tool,*args,**kwargs):
                value=dict(all_profiles[pathlib.Path(args[-1]).read_bytes()])
                value['ExpirationDate']=value['ExpirationDate'].replace(tzinfo=None)
                return plistlib.dumps(value)
            with patch.object(dt,'apple_tool',side_effect=decode),patch.object(dt,'emit'):
                async with dt.fresh_profile_request(work,BUNDLE,SERIAL,old,home):
                    self.assertFalse(old_path.exists())
                    self.assertEqual(new_path.read_bytes(),b'new')
                    self.assertTrue(alias.is_symlink())
                    self.assertEqual(other.read_bytes(),b'other')
                    self.assertEqual(wild.read_bytes(),b'wild')
                    self.assertEqual(len(list(dt.profile_backup_root(home).glob('profile-*/old.mobileprovision'))),1)
            self.assertEqual(old_path.read_bytes(),b'old')
            self.assertEqual(list(dt.profile_backup_root(home).glob('profile-*')),[])

    async def test_fresh_request_preserves_replacement_and_original_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);work=home/'work';work.mkdir()
            root=dt.profile_directories(home)[0];root.mkdir(parents=True)
            old_path=root/'old.mobileprovision';old_path.write_bytes(b'old')
            old=profile();value=dict(old);value['ExpirationDate']=value['ExpirationDate'].replace(tzinfo=None)
            with patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(value))),patch.object(dt,'emit'):
                async with dt.fresh_profile_request(work,BUNDLE,SERIAL,old,home):
                    self.assertFalse(old_path.exists())
                    old_path.write_bytes(b'new returned by Xcode')
            self.assertEqual(old_path.read_bytes(),b'new returned by Xcode')
            backups=list(dt.profile_backup_root(home).glob('profile-*/old.mobileprovision'))
            self.assertEqual(len(backups),1)
            self.assertEqual(backups[0].read_bytes(),b'old')
            self.assertTrue((backups[0].parent/'original.json').exists())

    async def test_fresh_request_restores_on_build_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);work=home/'work';work.mkdir()
            root=dt.profile_directories(home)[1];root.mkdir(parents=True)
            source=root/'old.mobileprovision';source.write_bytes(b'old')
            old=profile();value=dict(old);value['ExpirationDate']=value['ExpirationDate'].replace(tzinfo=None)
            with patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(value))),patch.object(dt,'emit'):
                with self.assertRaisesRegex(dt.DeviceError,'failed build'):
                    async with dt.fresh_profile_request(work,BUNDLE,SERIAL,old,home):
                        self.assertFalse(source.exists())
                        raise dt.DeviceError('failed build')
            self.assertEqual(source.read_bytes(),b'old')

    async def test_get_quick_profile_requests_fresh_apple_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=pathlib.Path(tmp);work=home/'work';work.mkdir()
            root=dt.profile_directories(home)[0];root.mkdir(parents=True)
            stale=root/'stale.mobileprovision';stale.write_bytes(b'old')
            output=work/'DerivedData/Build/Products/Debug-iphoneos/QuickProvision.app/embedded.mobileprovision'
            old=profile();value=dict(old);value['ExpirationDate']=value['ExpirationDate'].replace(tzinfo=None)
            async def tool(tool,*args,**kwargs):
                if tool==dt.SECURITY:return plistlib.dumps(value)
                self.assertEqual(tool,dt.XCODEBUILD);self.assertFalse(stale.exists())
                self.assertIn('PRODUCT_BUNDLE_IDENTIFIER='+BUNDLE,args)
                output.parent.mkdir(parents=True);output.write_bytes(b'new');return b''
            with patch.object(dt.Path,'home',return_value=home),patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'cached_archive_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',side_effect=tool),patch.object(dt,'provision_command',return_value=['PRODUCT_BUNDLE_IDENTIFIER='+BUNDLE,'build']),patch.object(dt,'emit'):
                result=await dt.get_quick_profile(work,BUNDLE,TEAM,SERIAL,preferred=FINGERPRINT,newer_than=old['ExpirationDate'].timestamp(),compatible=lambda p:True,renewal_base=old)
            self.assertEqual(result.read_bytes(),b'new')
            self.assertEqual(stale.read_bytes(),b'old')

    async def test_prepare_same_profile_has_explicit_prewrite_status(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=pathlib.Path(tmp)/'old.mobileprovision';path.write_bytes(b'old')
            old=profile();value=dict(old);value['ExpirationDate']=value['ExpirationDate'].replace(tzinfo=None)
            with patch.object(dt,'get_quick_profile',AsyncMock(return_value=path)) as get,patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(value))):
                with self.assertRaisesRegex(dt.ProfileNotExtended,'expiry remains'):
                    await dt.prepare_profile_refresh(old,TEAM,FINGERPRINT,BUNDLE,SERIAL)
                self.assertEqual(get.await_args.kwargs['renewal_base'],old)

    async def test_cached_only_never_builds(self):
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(dt,'signing_teams',AsyncMock(return_value=[{'id':TEAM}])),patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)),patch.object(dt,'apple_tool',AsyncMock()) as build:
                with self.assertRaisesRegex(dt.DeviceError,'No newer compatible profile'):
                    await dt.get_quick_profile(pathlib.Path(tmp),BUNDLE,TEAM,SERIAL,cached_only=True)
                build.assert_not_awaited()

    async def test_real_error_not_buried_in_warning(self):
        warning='No provisioning profile provider found for profile '+('x'*500)
        detail=dt.xcode_failure_detail((warning+'\n')*20,'project.pbxproj: error: No profiles for app were found\n** BUILD FAILED **')
        self.assertIn('No profiles for app were found',detail)
        self.assertNotIn('No provisioning profile provider found',detail)
