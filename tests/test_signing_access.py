"""Signing access preflight: no password collection, ACL mutation or device I/O."""
import argparse
import asyncio
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import device_tools as dt
from test_signing import IDENTITY, TEAM

ROW = dict(id=TEAM, name='Apple Development: Test', identity=IDENTITY)

class SigningAccess(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.discovery=AsyncMock(return_value=[ROW])
        self.probe=AsyncMock()
        for name,value in [('signing_teams',self.discovery),('signing_probe',self.probe),('emit',lambda *a,**kw:None)]:
            context=patch.object(dt,name,value);context.start();self.addCleanup(context.stop)

    async def test_authorizes_exact_selected_development_identity(self):
        await dt.authorize_signing(TEAM,IDENTITY)
        self.probe.assert_awaited_once_with(IDENTITY)

    async def test_changed_key_fails_before_signing(self):
        with self.assertRaisesRegex(dt.DeviceError,'changed'):
            await dt.authorize_signing(TEAM,'A'*40)
        self.probe.assert_not_awaited()

    async def test_wrong_team_fails(self):
        with self.assertRaisesRegex(dt.DeviceError,'changed'):
            await dt.authorize_signing('TESTTEAM02',IDENTITY)
        self.probe.assert_not_awaited()

    async def test_invalid_or_adhoc_identity_never_probed(self):
        for bad in ('-', '', None, 'x;echo hi'):
            with self.subTest(bad=bad),self.assertRaises(dt.DeviceError):
                await dt.authorize_signing(TEAM,bad)
        self.discovery.assert_not_awaited();self.probe.assert_not_awaited()

    async def test_denied_access_stops_with_clear_error(self):
        self.probe.side_effect=dt.DeviceError('codesign failed: User canceled')
        with self.assertRaisesRegex(dt.DeviceError,'No IPA was signed or installed'):
            await dt.authorize_signing(TEAM,IDENTITY)

    async def test_timeout_is_not_retried(self):
        self.probe.side_effect=TimeoutError()
        with self.assertRaisesRegex(dt.DeviceError,'Signing access test failed'):
            await dt.authorize_signing(TEAM,IDENTITY)
        self.probe.assert_awaited_once()

    async def test_setup_is_independent_of_device(self):
        await dt.run_action(argparse.Namespace(action='authorize-signing',team=TEAM,preferred_identity=IDENTITY))
        self.probe.assert_awaited_once_with(IDENTITY)

class ProbeLifecycle(unittest.IsolatedAsyncioTestCase):
    async def test_probe_signs_and_verifies_only_disposable_copy(self):
        calls=[]
        async def apple(tool,*args,**kwargs):
            calls.append((tool,args));self.assertTrue(Path(args[-1]).is_file());return b''
        with patch.object(dt,'apple_tool',side_effect=apple):
            await dt.signing_probe(IDENTITY)
        self.assertEqual([tool for tool,_ in calls],[dt.CODESIGN,dt.CODESIGN])
        self.assertEqual(calls[0][1][:4],('--force','--sign',IDENTITY,'--timestamp=none'))
        self.assertEqual(calls[1][1][:2],('--verify','--strict'))
        self.assertEqual(calls[0][1][-1],calls[1][1][-1]);self.assertFalse(Path(calls[0][1][-1]).exists())

    async def test_failed_probe_is_removed_without_verify(self):
        calls=[]
        async def apple(tool,*args,**kwargs):
            calls.append(args);raise dt.DeviceError('denied')
        with patch.object(dt,'apple_tool',side_effect=apple),self.assertRaises(dt.DeviceError):
            await dt.signing_probe(IDENTITY)
        self.assertEqual(len(calls),1);self.assertFalse(Path(calls[0][-1]).exists())

    def test_preferred_identity_must_be_authorized_and_present(self):
        other='F'*40
        output=f'1) {IDENTITY} "Apple Development: Test"\n2) {other} "Apple Development: Other"'
        self.assertEqual(dt.select_signing_identity(output,{IDENTITY,other},other),other)
        self.assertEqual(dt.select_signing_identity(output,{IDENTITY},other),IDENTITY)
        self.assertEqual(dt.select_signing_identity(output,{IDENTITY,'A'*40},'A'*40),IDENTITY)

@unittest.skipUnless(sys.platform=='darwin' and os.environ.get('MIRROR_XCODE_SMOKE')=='1','actual disposable ad-hoc signing test runs in macOS CI')
class MacSigningProbe(unittest.TestCase):
    def test_disposable_executable_can_be_signed(self):
        # Only the low-level probe is used here. The user-facing operation
        # requires a real, selected Apple Development certificate, never '-'.
        asyncio.run(dt.signing_probe('-'))
