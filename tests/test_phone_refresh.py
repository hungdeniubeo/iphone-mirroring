"""An explicit handoff to SideStore never changes Mac-side signing policy."""
import copy
import hashlib
import unittest
from datetime import datetime, timezone, timedelta
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from uuid import uuid4

import device_tools as dt

SERIAL = '00008120-1234567890123456'
TEAM = 'TESTTEAM01'
APP = 'com.kdt.livecontainer.' + TEAM
CERT = b'test developer'
SIGNER = hashlib.sha1(CERT).hexdigest().upper()
RAW = {'CFBundleDisplayName': 'LiveContainer', 'CFBundleShortVersionString': '3.8.0',
       'ApplicationIdentifier': TEAM+'.'+APP, 'TeamIdentifier': TEAM, 'PlugIns': ['extension']}
NOW = datetime.now(timezone.utc)


def profile(days=3):
    return dict(UUID=str(uuid4()), ExpirationDate=NOW+timedelta(days=days),
                Platform=['iOS'], ProvisionedDevices=[SERIAL], TeamIdentifier=[TEAM],
                ApplicationIdentifierPrefix=[TEAM], DeveloperCertificates=[CERT],
                Entitlements={'application-identifier': TEAM+'.'+APP, 'get-task-allow': True,
                              'com.apple.developer.team-identifier': TEAM})


def snapshot(p, version='3.8.0'):
    return ({'bundleID': APP, 'version': version, 'profileExpiry': p['ExpirationDate'].timestamp()},
            RAW, [p])


class PhoneRefreshTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.args=SimpleNamespace(bundle=APP, device=SERIAL, app_version='3.8.0', phone_route='sidestore',
                                  auto_renew=False, renew_bundle=[])
        self.phones=AsyncMock(return_value=[SimpleNamespace(serial=SERIAL,is_usb=True)])
        self.old=profile()
        self.new=profile(7)
        self.read=self.enterContext(patch.object(dt,'read_renewal_target',new_callable=AsyncMock))
        self.read.return_value=snapshot(self.old)
        self.pending=self.enterContext(patch.object(dt,'has_pending_update',return_value=False))
        self.tool=self.enterContext(patch.object(dt,'apple_tool',new_callable=AsyncMock))
        self.enterContext(patch.object(dt,'xcode_developer_environment',AsyncMock(return_value={})))
        self.enterContext(patch.object(dt.asyncio,'sleep',new_callable=AsyncMock))
        self.emit=self.enterContext(patch.object(dt,'emit'))
        for name in ('install_profile_refresh','prepare_profile_refresh','quick_install','renew_apps'):
            fn=self.enterContext(patch.object(dt,name))
            self.addCleanup(fn.assert_not_called)

    async def refresh(self):
        await dt.refresh_on_iphone(self.args,SERIAL,self.phones,None,None)

    def results(self):
        return [call.kwargs for call in self.emit.call_args_list if call.args[0]=='renewal-readback']

    def test_only_matching_profile_gets_a_manual_route(self):
        def row(meta,p,identities=''):
            raw={APP:meta}
            return dt.annotate_profile_expiry(dt.normalize_apps(raw),raw,[p],SERIAL,identities)[0]
        entry=row(RAW,self.old)
        self.assertEqual(entry['renewalMethod'],'iphone')
        self.assertFalse(entry.get('renewable'))
        self.assertFalse(entry.get('profileRenewable'))
        self.assertNotIn('renewalMethod',row(RAW,profile(-1)))
        self.assertNotIn('renewalMethod',row(dict(RAW,TeamIdentifier='OTHERTEAM1'),self.old))
        self.assertFalse(dt.phone_refresh_supported(APP+'.widget',self.old,SERIAL))
        self.assertFalse(dt.phone_refresh_supported('com.example.livecontainer',self.old,SERIAL))
        local=row(dict(RAW,PlugIns=[]),self.old,'  1) '+SIGNER+' "Apple Development: Test"')
        self.assertEqual(local['renewalMethod'],'profile')
        with patch.object(dt,'library_entry',return_value=({'original':APP,'version':'3.8.0'},None)):
            dt.annotate_library([entry],SERIAL)
        self.assertEqual(entry['renewalMethod'],'ipa')

    async def test_open_sidestore_waits_through_transient_gap(self):
        self.read.side_effect=[snapshot(self.old),dt.RenewalTargetUnavailable(),snapshot(self.old),snapshot(self.new)]
        await self.refresh()
        self.tool.assert_awaited_once_with('/usr/bin/xcrun','devicectl','device','process','launch',
            '--device',SERIAL,'--payload-url','sidestore://',APP,timeout=20,environment={})
        self.assertEqual(self.results(),[dict(installedBundle=APP,previousExpiry=self.old['ExpirationDate'].timestamp(),
                                               renewedExpiry=self.new['ExpirationDate'].timestamp())])

    async def test_shortcut_is_fixed_and_verified(self):
        self.args.phone_route='shortcut'
        self.read.side_effect=[snapshot(self.old),snapshot(self.new)]
        await self.refresh()
        self.tool.assert_awaited_once()
        self.assertEqual(self.tool.await_args.args[-3:],('--payload-url','shortcuts://run-shortcut?name=Refresh%20IPA','com.apple.shortcuts'))
        self.assertEqual(len(self.results()),1)

    async def test_reject_stale_missing_automatic_or_unexpected_inputs(self):
        for changes in (dict(device='other'),dict(auto_renew=True),dict(renew_bundle=[APP]),
                        dict(phone_route='file:///tmp/test'),dict(bundle='com.other.app'),
                        dict(app_version='1'),dict(app_version=None)):
            with self.subTest(changes=changes),patch.dict(vars(self.args),changes),self.assertRaises(dt.DeviceError):
                await self.refresh()
        self.pending.return_value=True
        with self.assertRaises(dt.DeviceError):
            await self.refresh()
        self.tool.assert_not_awaited()

    async def test_changed_phone_before_launch(self):
        self.phones.return_value[0].serial='00008120-0000000000000000'
        with self.assertRaises(dt.DeviceError):
            await self.refresh()
        self.tool.assert_not_awaited()

    async def test_launch_failure_does_not_retry(self):
        self.tool.side_effect=dt.DeviceError('Device locked')
        with self.assertRaises(dt.PhoneRefreshUnverified):
            await self.refresh()
        self.tool.assert_awaited_once()
        self.assertEqual(self.results(),[])

    async def test_successful_launch_alone_is_not_a_renewal(self):
        with self.assertRaises(dt.PhoneRefreshUnverified):
            await self.refresh()
        self.tool.assert_awaited_once()
        self.assertEqual(self.results(),[])

    async def test_reject_different_identity_capabilities_or_version_on_readback(self):
        for bad in ['certificate','grants','UUID','version','device','disconnected']:
            new=copy.deepcopy(self.new)
            if bad=='certificate':new['DeveloperCertificates']=[b'other']
            if bad=='grants':new['Entitlements']['new.grant']=True
            if bad=='UUID':new['UUID']=self.old['UUID']
            if bad=='device':new['ProvisionedDevices']=['other']
            result=snapshot(new,version='4' if bad=='version' else '3.8.0')
            self.read.side_effect=[snapshot(self.old),ConnectionError() if bad=='disconnected' else result]
            with self.subTest(bad=bad),self.assertRaises(dt.PhoneRefreshUnverified):
                await self.refresh()
            self.assertEqual(self.results(),[])
