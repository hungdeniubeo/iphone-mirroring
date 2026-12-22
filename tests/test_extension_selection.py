"""Optional extension removal is confined to signing copies, with exact IDs."""
import argparse
import pathlib
import plistlib
import tempfile
import unittest
import zipfile
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, patch

import device_tools as dt
from test_signing import BUNDLE, TEAM, IDENTITY, ipa, macho, profile

KEEP = BUNDLE+'.widget'
REMOVE = BUNDLE+'.localfilesshare'
PREFIX = 'Payload/Demo.app/'


def extension(name, bundle, folder='PlugIns'):
    base=PREFIX+folder+'/'+name+'.appex/'
    return [(base+'Info.plist',plistlib.dumps(dict(CFBundleIdentifier=bundle,
             CFBundleExecutable=name,CFBundleDisplayName=name,
             NSExtension={'NSExtensionPointIdentifier':'com.apple.share-services'}))),
            (base+name,macho()),(base+'resource.txt',b'resource')]


class ExtensionTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        self.root=pathlib.Path(temp.name)
        self.path=ipa(self.root/'original.ipa',extras=extension('Widget',KEEP)+extension('Files',REMOVE))
        self.original=self.path.read_bytes()
        self.work=self.root/'work';self.work.mkdir()

    async def test_inventory_and_exact_removal(self):
        rows=dt.inspect_ipa(self.path)['extensions']
        self.assertEqual([r['bundleID'] for r in rows],[REMOVE,KEEP])
        self.assertEqual(rows[0]['name'],'Files')
        self.assertEqual(rows[0]['point'],'com.apple.share-services')
        app,info=await dt.extract_for_signing(self.path,self.work,BUNDLE)
        dt.remove_selected_extensions(app,info,[REMOVE])
        self.assertFalse((app/'PlugIns/Files.appex').exists())
        self.assertEqual((app/'PlugIns/Widget.appex/resource.txt').read_bytes(),b'resource')
        self.assertEqual([p.name for p in dt.code_to_sign(app,info)],['Widget.appex'])
        self.assertEqual(self.path.read_bytes(),self.original)

    async def test_invalid_selection_leaves_everything_untouched(self):
        app,info=await dt.extract_for_signing(self.path,self.work,BUNDLE)
        for ids in [[BUNDLE],[REMOVE,REMOVE],[REMOVE,REMOVE.upper()],['../outside'],[REMOVE,'com.example.missing'],'string']:
            with self.assertRaises(dt.DeviceError):
                dt.remove_selected_extensions(app,info,ids)
            self.assertTrue((app/'PlugIns/Files.appex').is_dir())
            self.assertTrue((app/'PlugIns/Widget.appex').is_dir())

    async def test_only_recognized_non_nested_extensions_selectable(self):
        p=ipa(self.root/'other.ipa',extras=extension('Files',REMOVE,'Extensions')+
              extension('Duplicate',REMOVE,'PlugIns')+extension('Wrong','com.other.app')+
              extension('Nested',KEEP)+[(PREFIX+'PlugIns/Nested.appex/Extra.app/Info.plist',b'bad')])
        self.assertEqual(dt.inspect_ipa(p)['extensions'],[])

    async def test_default_keeps_all(self):
        app,info=await dt.extract_for_signing(self.path,self.work,BUNDLE)
        dt.remove_selected_extensions(app,info,None)
        self.assertEqual({p.name for p in dt.code_to_sign(app,info)},{'Files.appex','Widget.appex'})
        self.assertEqual(dt.verify_extension_selection(dt.inspect_ipa(self.path),[]),[])

    async def test_sign_kept_extension_only_requests_profile(self):
        main_profile=self.root/'main.mobileprovision';main_profile.write_bytes(b'main')
        child_profile=self.root/'child.mobileprovision';child_profile.write_bytes(b'child')
        expires=(datetime.now(timezone.utc)+timedelta(days=7)).replace(tzinfo=None)
        main=profile(ExpirationDate=expires);child=profile(ExpirationDate=expires)
        child['Entitlements']['application-identifier']=TEAM+'.'+KEEP
        signed={}
        async def apple(tool,*a,**kwargs):
            if a[0]=='cms':
                return plistlib.dumps(child if pathlib.Path(a[-1]).read_bytes()==b'child' else main)
            if a[0]=='find-identity':return f'1) {IDENTITY} "Apple Development: Test"'.encode()
            path=pathlib.Path(a[-1])
            if a[0]=='--display':return plistlib.dumps(signed[path]) if path in signed else b''
            if a[0]=='--force':
                signed[path]=plistlib.loads(pathlib.Path(a[a.index('--entitlements')+1]).read_bytes())
                (path/'_CodeSignature').mkdir()
                (path/'_CodeSignature/CodeResources').write_bytes(b'signature')
                return b''
            if a[0]=='--verify':return b''
            raise AssertionError(a)
        output=self.root/'signed.ipa'
        args=argparse.Namespace(path=str(self.path),profile=str(main_profile),output=str(output),
              new_bundle=BUNDLE,bundle=BUNDLE,allow_reduced=False,remove_extensions=[REMOVE])
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'apple_tool',side_effect=apple),patch.object(dt,'emit'),patch.object(dt,'matching_cached_profile',new=AsyncMock(return_value=child_profile)) as cached:
            await dt.sign_ipa(args,'DEVICE-A')
            cached.assert_awaited_once()
            self.assertEqual(cached.call_args.args[0],KEEP)
        self.assertEqual({p.name for p in signed},{'Demo.app','Widget.appex'})
        with zipfile.ZipFile(output) as z:
            self.assertTrue(any('Widget.appex/' in n for n in z.namelist()))
            self.assertFalse(any('Files.appex/' in n for n in z.namelist()))
        self.assertEqual(self.path.read_bytes(),self.original)

    async def test_unknown_selection_fails_before_apple_request(self):
        args=argparse.Namespace(path=str(self.path),profile=None,output=str(self.root/'signed.ipa'),
               new_bundle=BUNDLE,bundle=BUNDLE,allow_reduced=False,remove_extensions=['com.example.notpresent'])
        provider=AsyncMock()
        with patch.object(dt.sys,'platform','darwin'),patch.object(dt,'emit'):
            with self.assertRaisesRegex(dt.DeviceError,'missing or no longer selectable'):
                await dt.sign_ipa(args,'DEVICE-A',profile_provider=provider)
        provider.assert_not_awaited()
        self.assertFalse(pathlib.Path(args.output).exists())

    async def test_library_keeps_original_and_selection(self):
        target=dt.quick_bundle_id(BUNDLE,TEAM)
        args=argparse.Namespace(path=str(self.path),bundle=BUNDLE,team=TEAM,allow_reduced=False,
                                remember=True,remove_extensions=[REMOVE])
        fake=AsyncMock(return_value=dict(signingIdentity=IDENTITY,signingIdentifier=TEAM+'.'+target))
        with patch.object(dt,'library_root',return_value=self.root/'library'),patch.object(dt,'quick_install',fake),patch.object(dt,'emit'):
            await dt.install_and_remember(args,'DEVICE-A',None,None,None)
            record,archive=dt.library_entry('DEVICE-A',target)
            self.assertEqual(record['removedExtensions'],[REMOVE])
            self.assertEqual(archive.read_bytes(),self.original)
            self.assertEqual(fake.await_args.args[0].remove_extensions,[REMOVE])
            args.new_bundle=target;args.display_name='Rename'
            args.remove_extensions=None
            await dt.rename_saved_install(args,record,archive,'DEVICE-A',None,None,None)
            self.assertEqual(fake.await_args.args[0].remove_extensions,[REMOVE])
            self.assertEqual(dt.library_entry('DEVICE-A',target)[0]['removedExtensions'],[REMOVE])
