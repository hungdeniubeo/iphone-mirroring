"""Offline IPA validation and USB action contracts, using fake device services."""
import argparse
import contextlib
import io
import json
import os
import pathlib
import plistlib
import sys
import tempfile
import types
import unittest
import warnings
import zipfile
from unittest.mock import AsyncMock, patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import device_tools as dt
from test_bridge import bridge


def usb(serial, is_usb=True):
    return types.SimpleNamespace(serial=serial, is_usb=is_usb)


def write_ipa(path, *, info=None, extras=None, executable=True, profile=True, resources=True):
    with zipfile.ZipFile(path, 'w') as z:
        if info is None:
            info = dict(CFBundleIdentifier='com.example.demo', CFBundleExecutable='Demo',
                        CFBundleDisplayName='Ứng dụng 🧪', CFBundleShortVersionString='1.2')
        z.writestr('Payload/Demo.app/Info.plist', plistlib.dumps(info) if isinstance(info, dict) else info)
        if executable:
            z.writestr('Payload/Demo.app/Demo', b'not executable: test fixture')
        if profile:
            z.writestr('Payload/Demo.app/embedded.mobileprovision', b'fixture')
        if resources:
            z.writestr('Payload/Demo.app/_CodeSignature/CodeResources', b'fixture')
        for name, value in extras or []:
            z.writestr(name, value)
    return path


class IPA(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = pathlib.Path(self.temp.name) / 'signed test.ipa'

    def test_metadata_unicode(self):
        value = dt.inspect_ipa(write_ipa(self.path))
        self.assertEqual(value['name'], 'Ứng dụng 🧪')
        self.assertEqual(value['bundleID'], 'com.example.demo')
        self.assertEqual(value['version'], '1.2')
        self.assertEqual(value['size'], self.path.stat().st_size)
        self.assertTrue(value['profile'] and value['resources'])

    def test_unsigned_metadata_not_claimed_valid(self):
        value = dt.inspect_ipa(write_ipa(self.path, profile=False, resources=False))
        self.assertFalse(value['profile']); self.assertFalse(value['resources'])

    def test_case_insensitive_extension(self):
        self.assertEqual(dt.inspect_ipa(write_ipa(self.path.with_suffix('.IPA')))['bundleID'], 'com.example.demo')

    def test_metadata_fallbacks(self):
        v = dt.inspect_ipa(write_ipa(self.path, info={'CFBundleIdentifier':'org.example.test','CFBundleExecutable':'Demo','CFBundleVersion':'12'}))
        self.assertEqual((v['name'], v['version']), ('org.example.test','12'))

    def test_wrong_extension(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path.with_suffix('.zip')))

    def test_missing_file(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(self.path)

    def test_bad_zip(self):
        self.path.write_bytes(b'not zip')
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(self.path)

    def test_empty(self):
        self.path.touch()
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(self.path)

    def test_missing_executable(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, executable=False))

    def test_malformed_plist(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, info=b'broken'))

    def test_missing_plist(self):
        with zipfile.ZipFile(self.path,'w') as z: z.writestr('Payload/Demo.app/Demo',b'test')
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(self.path)

    def test_missing_bundle(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, info={'CFBundleExecutable':'Demo'}))

    def test_multiple_main_apps(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, extras=[('Payload/Other.app/Info.plist', b'test')]))

    def test_embedded_extension_is_not_main_app(self):
        self.assertEqual(dt.inspect_ipa(write_ipa(self.path, extras=[('Payload/Demo.app/PlugIns/Ext.appex/Info.plist', b'test')]))['bundleID'],'com.example.demo')

    def test_duplicate_entry(self):
        with warnings.catch_warnings():
            warnings.simplefilter('ignore')
            with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, extras=[('Payload/Demo.app/Demo', b'duplicate')]))

    def test_input_size_limit(self):
        with patch.object(dt,'MAX_IPA',10):
            with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path))

    def test_expansion_limit(self):
        with patch.object(dt,'MAX_EXPANDED',10):
            with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path))

    def test_entry_limit(self):
        with patch.object(dt,'MAX_ENTRIES',1):
            with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path))

    def test_plist_limit(self):
        with patch.object(dt,'MAX_PLIST',10):
            with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path))


def invalid_entry(name):
    def test(self):
        with self.assertRaises(dt.DeviceError): dt.inspect_ipa(write_ipa(self.path, extras=[(name,b'x')]))
    return test
for name,path in [('absolute','/tmp/file'),('traversal','Payload/../evil'),('backslash','Payload\\evil'),('double_slash','Payload//evil'),('dot','Payload/./evil'),('drive','C:/evil')]:
    setattr(IPA,'test_reject_'+name,invalid_entry(path))


class Identity(unittest.TestCase):
    def test_single_usb(self): self.assertEqual(dt.choose_usb([usb('A')]),'A')
    def test_wifi_ignored(self): self.assertEqual(dt.choose_usb([usb('W',False),usb('A')]),'A')
    def test_duplicate_transport(self): self.assertEqual(dt.choose_usb([usb('A'),usb('A')]),'A')
    def test_no_usb(self):
        with self.assertRaises(dt.DeviceError): dt.choose_usb([usb('W',False)])
    def test_two_usb(self):
        with self.assertRaises(dt.DeviceError): dt.choose_usb([usb('A'),usb('B')])
    def test_expected_device(self): self.assertEqual(dt.choose_usb([usb('A')],'A'),'A')
    def test_changed_device(self):
        with self.assertRaises(dt.DeviceError): dt.choose_usb([usb('B')],'A')
    def test_normalize_apps(self):
        data={'org.example.z':{'CFBundleName':'Z'}, 'org.example.a':{'CFBundleDisplayName':'a','CFBundleVersion':'3'},'bad/identifier':{},'org.bad':None}
        rows=dt.normalize_apps(data)
        self.assertEqual([r['bundleID'] for r in rows],['org.example.a','org.example.z'])
        self.assertEqual(rows[0]['version'],'3')
    def test_validate_bad_id(self):
        for value in ('','com..a','a/b','a b','a'*256,123,None):
            with self.subTest(value=value),self.assertRaises(dt.DeviceError): dt.validate_bundle_id(value)


class ErrorDetails(unittest.TestCase):
    def native(self, kind, message):
        return type(kind, (Exception,), {})(message)

    def test_preserves_signature_error(self):
        detail=dt.describe_error(self.native('AppInstallError','ApplicationVerificationFailed: 0xe8008015'), 'install')
        self.assertIn('0xe8008015',detail);self.assertIn('provisioning',detail);self.assertIn('Sign IPA',detail)

    def test_does_not_misdiagnose_storage(self):
        detail=dt.describe_error(self.native('StreamingZipConduitError','NoSpace'), 'install')
        self.assertIn('Free storage',detail);self.assertIn('NoSpace',detail);self.assertNotIn('signature',detail)

    def test_incompatible_app(self):
        detail=dt.describe_error(self.native('AppInstallError','Unsupported architecture'), 'install')
        self.assertIn('iPhone model and iOS version',detail)

    def test_restrictions(self):
        detail=dt.describe_error(self.native('AppInstallError','InstallProhibited'), 'install')
        self.assertIn('restrictions',detail)

    def test_unknown_native_error_preserved(self):
        detail=dt.describe_error(self.native('AppInstallError','MIInstallerErrorDomain 9'), 'install')
        self.assertIn('MIInstallerErrorDomain 9',detail);self.assertNotIn('signature',detail)

    def test_permission_error(self):
        detail=dt.describe_error(PermissionError('Operation not permitted'), 'inspect')
        self.assertIn('Files and Folders',detail);self.assertIn('Operation not permitted',detail)

    def test_connection_error(self):
        detail=dt.describe_error(self.native('ConnectionTerminatedError','Connection closed'), 'install')
        self.assertIn('refresh',detail);self.assertIn('USB connection',detail)

    def test_timeout(self):
        self.assertIn('timed out',dt.describe_error(TimeoutError(), 'snapshot'))

    def test_generic_error_keeps_class_and_message(self):
        detail=dt.describe_error(TypeError('unexpected keyword argument'), 'install')
        self.assertIn('TypeError: unexpected keyword argument',detail)

    def test_device_error_exact(self):
        self.assertEqual(dt.describe_error(dt.DeviceError('Connect one iPhone.'), 'snapshot'),'Connect one iPhone.')

    def test_error_message_bounded(self):
        self.assertLess(len(dt.describe_error(RuntimeError('x'*100000), 'install')),1600)


class FakeLockdown:
    udid='A';has_developer_mode=True
    all_values={'DeviceName':'Test iPhone','ProductType':'iPhone99,1','ProductVersion':'27.1'}
    async def __aenter__(self): return self
    async def __aexit__(self,*_): pass
    async def get_developer_mode_status(self): return True
    async def get_value(self,domain,key): return {'BatteryCurrentCapacity':85,'TotalDataCapacity':1000,'TotalDataAvailable':400}.get(key)


class DeviceActions(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.path=write_ipa(pathlib.Path(self.temp.name)/'test.ipa')
        self.lock=FakeLockdown()
        self.proxy=types.SimpleNamespace(get_apps=AsyncMock(return_value={'com.example.demo':{'CFBundleName':'Demo'}}), send_package=AsyncMock(), uninstall=AsyncMock())
        self.streaming=types.SimpleNamespace(install=AsyncMock())
        self.staged=bytearray();self.read_offset=0
        async def fopen(path,mode='r'):
            if mode=='w': self.staged.clear()
            self.read_offset=0
            return 1 if mode=='w' else 2
        async def fwrite(handle,chunk):
            self.assertEqual(handle,1);self.staged.extend(chunk)
        async def fread(handle,count):
            self.assertEqual(handle,2)
            chunk=bytes(self.staged[self.read_offset:self.read_offset+count]);self.read_offset+=len(chunk)
            return chunk
        async def stat(path): return {'st_ifmt':'S_IFREG','st_size':len(self.staged)}
        self.afc=types.SimpleNamespace(makedirs=AsyncMock(),fopen=AsyncMock(side_effect=fopen),fwrite=AsyncMock(side_effect=fwrite),
                                       fread=AsyncMock(side_effect=fread),fclose=AsyncMock(),stat=AsyncMock(side_effect=stat),rm_single=AsyncMock())
        self.list_devices=AsyncMock(return_value=[usb('A')]);self.create=AsyncMock(return_value=self.lock)
        @contextlib.asynccontextmanager
        async def proxy(**_): yield self.proxy
        @contextlib.asynccontextmanager
        async def stream(*_): yield self.streaming
        @contextlib.asynccontextmanager
        async def afc(*_): yield self.afc
        modules={
            'pymobiledevice3':types.ModuleType('pymobiledevice3'),
            'pymobiledevice3.usbmux':types.SimpleNamespace(list_devices=self.list_devices),
            'pymobiledevice3.lockdown':types.SimpleNamespace(create_using_usbmux=self.create),
            'pymobiledevice3.services':types.ModuleType('pymobiledevice3.services'),
            'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=proxy),
            'pymobiledevice3.services.streaming_zip_conduit':types.SimpleNamespace(StreamingZipConduitService=stream),
            'pymobiledevice3.services.afc':types.SimpleNamespace(AfcService=afc),
        }
        m=patch.dict(sys.modules,modules);m.start();self.addCleanup(m.stop)
        self.events=[]
        e=patch.object(dt,'emit',side_effect=lambda event,**kw:self.events.append((event,kw)));e.start();self.addCleanup(e.stop)

    def args(self,action,**kw):
        return argparse.Namespace(**dict(dict(action=action,path=str(self.path),device='A',bundle='com.example.demo',developer=True,streaming=False,parent=0),**kw))

    async def test_snapshot(self):
        await dt.run_action(self.args('snapshot',device=None))
        result=self.events[-1][1]
        self.assertEqual(result['device']['battery'],85);self.assertEqual(result['device']['ios'],'27.1')
        self.assertEqual(result['apps'][0]['bundleID'],'com.example.demo')
        self.proxy.get_apps.assert_awaited_once_with(application_type='User')
        self.create.assert_awaited_once_with(serial='A',connection_type='USB',pair_timeout=20)

    async def test_inspect_no_device_access(self):
        await dt.run_action(self.args('inspect'))
        self.list_devices.assert_not_awaited();self.assertEqual(self.events[-1][0],'ipa')

    async def test_install_correct_device(self):
        await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_awaited_once()
        cmd,options,callback,remote=self.proxy.send_package.await_args.args
        self.assertEqual((cmd,options),('Install',{'PackageType':'Developer'}))
        self.assertTrue(remote.startswith(dt.STAGING_DIRECTORY+'/'));self.assertTrue(remote.endswith('.ipa'))
        self.assertEqual(bytes(self.staged),self.path.read_bytes())
        self.assertEqual(self.read_offset,self.path.stat().st_size)
        self.assertEqual(self.list_devices.await_count,3)
        self.afc.rm_single.assert_awaited_once_with(remote,force=True)
        self.assertEqual(self.afc.fclose.await_count,2)
        self.assertIn('USB verified',self.events[-1][1]['text'])
        self.streaming.install.assert_not_awaited()

    async def test_verified_upgrade_command(self):
        check=AsyncMock()
        await dt.verified_install(self.lock,self.path,dt.inspect_ipa(self.path),True,'A',self.list_devices,lambda _:None,before_install=check,upgrade=True)
        check.assert_awaited_once()
        self.assertEqual(self.proxy.send_package.await_args.args[:2],('Upgrade',{'PackageType':'Developer'}))
        self.proxy.uninstall.assert_not_awaited()

    async def test_verified_customer_package(self):
        await dt.run_action(self.args('install',developer=False))
        self.assertEqual(self.proxy.send_package.await_args.args[1],{})

    async def test_verified_chunks_and_progress(self):
        with patch.object(dt,'TRANSFER_CHUNK',101):
            await dt.run_action(self.args('install'))
        writes=self.afc.fwrite.await_args_list
        self.assertGreater(len(writes),1)
        self.assertTrue(all(len(call.args[1])<=101 for call in writes))
        self.assertEqual(b''.join(call.args[1] for call in writes),self.path.read_bytes())
        values=[event[1]['percent'] for event in self.events if 'percent' in event[1]]
        self.assertEqual(values,sorted(values));self.assertEqual(values[-1],90)
        self.assertEqual(len(writes),self.afc.fread.await_count)

    async def test_same_size_corruption_stops_before_install(self):
        original=self.afc.fread.side_effect
        async def corrupt(handle,count):
            chunk=await original(handle,count)
            return bytes([chunk[0]^1])+chunk[1:]
        self.afc.fread.side_effect=corrupt
        with self.assertRaisesRegex(dt.DeviceError,'staged IPA differs'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited();self.streaming.install.assert_not_awaited()
        self.afc.rm_single.assert_awaited_once()

    async def test_truncated_staged_file(self):
        self.afc.stat.side_effect=None
        self.afc.stat.return_value={'st_ifmt':'S_IFREG','st_size':1}
        with self.assertRaisesRegex(dt.DeviceError,'size differs'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited();self.afc.fread.assert_not_awaited()
        self.afc.rm_single.assert_awaited_once()

    async def test_short_read_stops_install(self):
        self.afc.fread.side_effect=None;self.afc.fread.return_value=b''
        with self.assertRaisesRegex(dt.DeviceError,'read was incomplete'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited();self.afc.rm_single.assert_awaited_once()
        self.assertEqual(self.afc.fclose.await_count,2)

    async def test_failed_write_cleans_staged_file(self):
        self.afc.fwrite.side_effect=OSError('USB write failed')
        with self.assertRaisesRegex(OSError,'USB write failed'):
            await dt.run_action(self.args('install'))
        self.afc.fclose.assert_awaited_once_with(1);self.afc.rm_single.assert_awaited_once()
        self.proxy.send_package.assert_not_awaited();self.streaming.install.assert_not_awaited()

    async def test_device_swapped_after_upload(self):
        self.list_devices.side_effect=[[usb('A')],[usb('A')],[usb('B')]]
        with self.assertRaisesRegex(dt.DeviceError,'connected iPhone changed'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited();self.afc.rm_single.assert_awaited_once()

    async def test_signature_error_preserves_verified_transfer(self):
        self.proxy.send_package.side_effect=type('AppInstallError',(Exception,),{})('ApplicationVerificationFailed: 0xe8008001')
        self.afc.rm_single.side_effect=OSError('cleanup failed')
        with self.assertRaises(dt.DeviceError) as result:
            await dt.run_action(self.args('install'))
        message=str(result.exception)
        self.assertIn('USB transfer verified',message);self.assertIn('0xe8008001',message);self.assertIn('Sign IPA',message)
        self.proxy.send_package.assert_awaited_once();self.streaming.install.assert_not_awaited()
        self.afc.rm_single.assert_awaited_once()

    async def test_remote_size_changed_during_readback(self):
        size=self.path.stat().st_size
        self.afc.stat.side_effect=[{'st_ifmt':'S_IFREG','st_size':size},{'st_ifmt':'S_IFREG','st_size':size+1}]
        with self.assertRaisesRegex(dt.DeviceError,'staged IPA differs'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited()

    async def test_local_file_changed_during_upload(self):
        original=self.afc.fwrite.side_effect
        async def modify(handle,chunk):
            await original(handle,chunk)
            with self.path.open('ab') as out: out.write(b'x')
        self.afc.fwrite.side_effect=modify
        with self.assertRaisesRegex(dt.DeviceError,'changed during upload'):
            await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited();self.afc.rm_single.assert_awaited_once()

    async def test_streaming(self):
        await dt.run_action(self.args('install',streaming=True))
        self.streaming.install.assert_awaited_once();self.proxy.send_package.assert_not_awaited();self.afc.fopen.assert_not_awaited()

    async def test_uninstall_selected_user_app(self):
        await dt.run_action(self.args('uninstall'))
        self.proxy.uninstall.assert_awaited_once();self.assertEqual(self.proxy.uninstall.await_args.args[0],'com.example.demo')

    async def test_refuse_system_or_missing_app(self):
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('uninstall',bundle='com.apple.Preferences'))
        self.proxy.uninstall.assert_not_awaited()

    async def test_missing_expected_identity(self):
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('install',device=None))
        self.proxy.send_package.assert_not_awaited()

    async def test_phone_swapped_before_operation(self):
        self.list_devices.return_value=[usb('B')]
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('install'))
        self.create.assert_not_awaited()

    async def test_phone_swapped_after_lockdown(self):
        self.list_devices.side_effect=[[usb('A')],[usb('B')]]
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_not_awaited()

    async def test_wrong_paired_endpoint(self):
        self.lock.udid='B'
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('uninstall'))
        self.proxy.uninstall.assert_not_awaited()

    async def test_changed_bundle(self):
        with self.assertRaises(dt.DeviceError): await dt.run_action(self.args('install',bundle='com.example.other'))
        self.create.assert_not_awaited()

    async def test_no_retry_install_failure(self):
        self.proxy.send_package.side_effect=RuntimeError('connection lost')
        with self.assertRaisesRegex(dt.DeviceError,'USB transfer verified'): await dt.run_action(self.args('install'))
        self.proxy.send_package.assert_awaited_once();self.streaming.install.assert_not_awaited()

    async def test_optional_device_fields(self):
        self.lock.get_value=AsyncMock(side_effect=RuntimeError('not available'))
        self.lock.get_developer_mode_status=AsyncMock(side_effect=RuntimeError('not available'))
        info=await dt.device_info(self.lock,'A')
        self.assertIsNone(info['battery']);self.assertIsNone(info['total']);self.assertIsNone(info['developerMode'])


class Setup(unittest.IsolatedAsyncioTestCase):
    async def test_mount_command_pinned_usb(self):
        cmd=bridge.mount_command('A')
        self.assertEqual(cmd[-4:],['mounter','auto-mount','--udid','A'])
        self.assertNotIn('--replace',cmd)
    async def test_kernel_mount_command(self):
        self.assertEqual(bridge.mount_command('A',True)[-2:],['--tunnel','A:49151'])
    async def test_private_setup_status(self):
        with tempfile.TemporaryDirectory() as d:
            file=pathlib.Path(d)/'status.json';bridge.setup_status(file,'waiting','Connect USB')
            self.assertEqual(json.loads(file.read_text()),{'state':'waiting','message':'Connect USB'})
            self.assertEqual(file.stat().st_mode & 0o777,0o600)
            self.assertFalse(file.with_suffix('.tmp').exists())
    async def test_mount_success_and_error(self):
        # prepare_ddi classifies the outcome; prepare_usb owns retry/block UI.
        # Mock host enumeration too, so this test never depends on real USB.
        cases=[(0,b'Already mounted',{'A'},'ready'),
               (1,b'Developer Mode is disabled',{'A'},'developer-mode'),
               (1,b'Other error',{'A'},'retry'),
               (1,b'Connection lost',set(),'detached')]
        for code,output,serials,expected in cases:
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as d:
                file=pathlib.Path(d)/'status.json'
                proc=types.SimpleNamespace(returncode=code,communicate=AsyncMock(return_value=(output,None)))
                with patch.object(bridge.asyncio,'create_subprocess_exec',AsyncMock(return_value=proc)) as run,patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value=serials)),contextlib.redirect_stdout(io.StringIO()):
                    result=await bridge.prepare_ddi('A',argparse.Namespace(status_file=str(file),kernel=False,parent=0))
                    self.assertEqual(result,expected);self.assertEqual(run.await_args.kwargs['cwd'],str(pathlib.Path.home()))
                self.assertEqual(json.loads(file.read_text())['state'],'mounting')

    async def test_mount_coordinator_reports_blocked_status(self):
        for output,attempts,expected in [(b'Developer Mode is disabled',1,'Developer Mode required'),(b'Other error',3,'Developer Disk Image setup failed')]:
            with self.subTest(output=output), tempfile.TemporaryDirectory() as d:
                file=pathlib.Path(d)/'status.json'
                def process():
                    return types.SimpleNamespace(returncode=1,communicate=AsyncMock(return_value=(output,None)))
                with patch.object(bridge.asyncio,'create_subprocess_exec',new=AsyncMock(side_effect=[process() for _ in range(attempts)])) as run,patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value={'A'})),patch.object(bridge,'select_usb',new=AsyncMock(return_value='A')),patch.object(bridge.asyncio,'sleep',new=AsyncMock()),contextlib.redirect_stdout(io.StringIO()):
                    result=await bridge.prepare_usb(argparse.Namespace(status_file=str(file),kernel=False,parent=0))
                    self.assertIsNone(result);self.assertEqual(run.await_count,attempts)
                message=json.loads(file.read_text())
                self.assertEqual(message['state'],'blocked');self.assertIn(expected,message['message'])
    async def test_parent_exit_cleans_child(self):
        class Process:
            returncode=None
            def __init__(self): self.finished=bridge.asyncio.Event();self.terminated=False
            async def communicate(self): await self.finished.wait();return b'',None
            def terminate(self): self.terminated=True;self.returncode=-15;self.finished.set()
        proc=Process()
        with patch.object(bridge.asyncio,'create_subprocess_exec',AsyncMock(return_value=proc)),patch.object(bridge.os,'kill',side_effect=ProcessLookupError):
            with self.assertRaises(SystemExit): await bridge.prepare_ddi('A',argparse.Namespace(status_file=None,kernel=False,parent=1234))
        self.assertTrue(proc.terminated)


if __name__=='__main__': unittest.main()
