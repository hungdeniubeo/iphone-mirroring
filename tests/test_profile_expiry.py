import contextlib
import sys
import types
import unittest
from datetime import datetime, timezone
from unittest.mock import AsyncMock, call, patch
import device_tools
from device_tools import annotate_profile_expiry, device_profile_expiry

BUNDLE = 'test.demo'
APP_ID = 'TEAM.test.demo'
DATE = datetime(2030, 1, 1, tzinfo=timezone.utc)

def profile(app_id=APP_ID, date=DATE, team='TEAM'):
    return {'Entitlements': {'application-identifier': app_id,
                             'com.apple.developer.team-identifier': team},
            'ExpirationDate': date}

def match(metadata, profiles, bundle=BUNDLE):
    return annotate_profile_expiry([{'bundleID': bundle}], {bundle: metadata}, profiles)[0]

class ProfileExpiryTests(unittest.TestCase):
    def test_exact(self):
        self.assertEqual(match({'ApplicationIdentifier': APP_ID}, [profile()])['profileExpiry'], DATE.timestamp())

    def test_nested_entitlements(self):
        self.assertEqual(match({'Entitlements': {'application-identifier': APP_ID}}, [profile(date=DATE.replace(tzinfo=None))])['profileExpiry'], DATE.timestamp())

    def test_team_fallback(self):
        self.assertEqual(match({'TeamIdentifier': 'TEAM'}, [profile(), profile('OTHER.test.demo', team='OTHER')])['profileExpiry'], DATE.timestamp())

    def test_quick_install_fallback(self):
        bundle = 'com.iphonemirror.personal.testteam01.a' + 'a' * 32
        self.assertEqual(match({}, [profile('TESTTEAM01.'+bundle, team='TESTTEAM01')], bundle)['profileExpiry'], DATE.timestamp())

    def test_same_expiry_duplicates(self):
        self.assertEqual(match({'ApplicationIdentifier': APP_ID}, [profile(), profile()])['profileExpiry'], DATE.timestamp())

    def test_conflicting_dates(self):
        self.assertNotIn('profileExpiry', match({'ApplicationIdentifier': APP_ID}, [profile(), profile(date=DATE.replace(year=2031))]))

    def test_invalid_date_conflict(self):
        self.assertNotIn('profileExpiry', match({'ApplicationIdentifier': APP_ID}, [profile(), profile(date='invalid')]))

    def test_no_metadata_or_wrong_team(self):
        for metadata in ({}, {'ApplicationIdentifier': 'OTHER.test.demo'}, {'TeamIdentifier': 'OTHER'}):
            self.assertNotIn('profileExpiry', match(metadata, [profile()]))

    def test_store_app_and_wildcard(self):
        self.assertNotIn('profileExpiry', match({'ApplicationIdentifier': APP_ID, 'IsAppStoreVendable': True}, [profile()]))
        self.assertNotIn('profileExpiry', match({'ApplicationIdentifier': APP_ID}, [profile('TEAM.*')]))

    def test_conflicting_app_identity(self):
        self.assertNotIn('profileExpiry', match({'ApplicationIdentifier': APP_ID, 'Entitlements': {'application-identifier': 'OTHER.test.demo'}}, [profile()]))

    def test_old_expiry_cleared(self):
        rows = [{'bundleID': BUNDLE, 'profileExpiry': 1}]
        self.assertNotIn('profileExpiry', annotate_profile_expiry(rows, {}, [profile()])[0])

class ProfileServiceTests(unittest.IsolatedAsyncioTestCase):
    async def test_reads_only_and_returns_expiry(self):
        await self.check_service(False)

    async def test_refusal_keeps_app_list(self):
        await self.check_service(True)

    async def check_service(self, refused):
        lock = object()
        copy = AsyncMock(return_value=[types.SimpleNamespace(plist=profile())])
        if refused:
            copy.side_effect = PermissionError('device refused')
        @contextlib.asynccontextmanager
        async def service(target):
            self.assertIs(target, lock)
            yield types.SimpleNamespace(copy_all=copy)
        module = types.SimpleNamespace(MisagentService=service)
        with patch.dict(sys.modules, {'pymobiledevice3.services.misagent': module}):
            rows = await device_profile_expiry(lock, [{'bundleID': BUNDLE}], {BUNDLE: {'ApplicationIdentifier': APP_ID}})
        copy.assert_awaited_once()
        if refused:
            self.assertEqual(rows, [{'bundleID': BUNDLE}])
        else:
            self.assertEqual(rows[0]['profileExpiry'], DATE.timestamp())

class ManualExpirySnapshotTests(unittest.IsolatedAsyncioTestCase):
    async def test_manual_check_never_pairs_or_reconciles_installations(self):
        lockdown=types.SimpleNamespace(udid='phone')
        proxy=types.SimpleNamespace(get_apps=AsyncMock(return_value={}))
        @contextlib.asynccontextmanager
        async def connection():
            yield lockdown
        @contextlib.asynccontextmanager
        async def service(**kwargs):
            self.assertIs(kwargs['lockdown'],lockdown)
            yield proxy
        connect=AsyncMock(side_effect=lambda **_:connection())
        scan=AsyncMock(return_value=[types.SimpleNamespace(serial='phone',is_usb=True)])
        modules={
            'pymobiledevice3.usbmux':types.SimpleNamespace(list_devices=scan),
            'pymobiledevice3.lockdown':types.SimpleNamespace(create_using_usbmux=connect),
            'pymobiledevice3.services.installation_proxy':types.SimpleNamespace(InstallationProxyService=service),
            'pymobiledevice3.services.streaming_zip_conduit':types.SimpleNamespace(StreamingZipConduitService=None),
        }
        args=types.SimpleNamespace(action='snapshot',device=None,expiry_only=True)
        with patch.dict(sys.modules,modules), \
             patch.object(device_tools,'device_info',AsyncMock(return_value={'id':'phone'})), \
             patch.object(device_tools,'device_profile_expiry',AsyncMock(return_value=[])) as profiles, \
             patch.object(device_tools,'reconcile_pending_updates',AsyncMock()) as reconcile, \
             patch.object(device_tools,'emit') as emit:
            await device_tools.run_action(args)
        connect.assert_awaited_once_with(serial='phone',connection_type='USB',pair_timeout=20,autopair=False)
        profiles.assert_awaited_once()
        reconcile.assert_not_awaited()
        self.assertEqual(emit.call_args_list,[
            call('progress',text='Connecting to the selected iPhone…'),
            call('snapshot',device={'id':'phone'},apps=[]),
        ])
