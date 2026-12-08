"""Deterministic warm recovery tests; no USB hardware or third-party package required."""
import asyncio
import json
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import AsyncMock, patch

from test_bridge import FakeServer, bridge, _respond


class WarmRecovery(unittest.IsolatedAsyncioTestCase):
    async def test_detach_notification_tracks_only_target_usb(self):
        target = types.SimpleNamespace(serial='AA-BB', is_usb=True)
        wifi = types.SimpleNamespace(serial='AABB', is_usb=False)
        other = types.SimpleNamespace(serial='other', is_usb=True)
        mux = types.SimpleNamespace(devices=[], listen=AsyncMock(), close=AsyncMock())
        snapshots = iter([[wifi], [wifi, target], [wifi, target, other], [target], [wifi, other]])
        updates = []
        async def update():
            mux.devices = next(snapshots)
            updates.append(mux.devices)
        mux.receive_device_state_update = update
        detached = []
        await bridge.listen_usb_detach('aabb', lambda: detached.append(len(updates)),
                                       create=AsyncMock(return_value=mux))
        self.assertEqual(detached, [5])
        mux.close.assert_awaited_once()

    async def test_broken_event_listener_is_not_a_detach(self):
        mux = types.SimpleNamespace(devices=[], listen=AsyncMock(), close=AsyncMock(),
                                    receive_device_state_update=AsyncMock(side_effect=OSError('lost mux')))
        detached = []
        with self.assertRaises(OSError):
            await bridge.listen_usb_detach('phone', lambda: detached.append(True),
                                           create=AsyncMock(return_value=mux))
        self.assertEqual(detached, [])
        mux.close.assert_awaited_once()

    async def test_resume_ack_is_fenced_and_waits_for_current_session(self):
        with tempfile.TemporaryDirectory() as folder:
            args = types.SimpleNamespace(status_file=str(Path(folder)/'status.json'), parent=10)
            resume = Path(folder)/'resume'
            resume.write_text('old')
            stop = asyncio.Event()
            task = asyncio.create_task(bridge.wait_resume_permission(args, 'current', stop))
            await asyncio.sleep(.01)
            self.assertFalse(task.done())
            resume.write_text('current')
            self.assertTrue(await asyncio.wait_for(task, .5))
            waiting = asyncio.create_task(bridge.wait_resume_permission(args, 'next', stop))
            stop.set()
            self.assertFalse(await asyncio.wait_for(waiting, .5))

    async def test_three_sessions_same_process_no_ddi_remount_or_overlap(self):
        stop = asyncio.Event()
        calls, epochs = [], []
        live = 0
        class Tunnel:
            async def aopen(self):
                nonlocal live
                self_test.assertEqual(live, 0)
                live += 1
                calls.append('open')
                return types.SimpleNamespace(udid='PHONE')
            async def aclose(self):
                nonlocal live
                live -= 1
                calls.append('close')
        class Server:
            def __init__(self, rsd, **kwargs):
                self._device_disconnected = asyncio.Event()
                self_test.assertEqual(kwargs['bind'], '127.0.0.1')
                self_test.assertFalse(kwargs['motion_idr'])
            async def serve(self):
                epochs.append(self._native_epoch)
                self_test.assertIs(self._native_stop_event, stop)
                self._device_disconnected.set()
                if len(epochs) == 3:
                    stop.set()
        self_test = self
        def make(serial):
            self.assertEqual(serial.casefold(), 'phone')
            return Tunnel()
        args = types.SimpleNamespace(status_file=None, parent=0, port=0, rctl=False)
        with patch.object(bridge, 'select_usb', new=AsyncMock(return_value='phone')) as select, \
             patch.object(bridge, 'prepare_ddi', new=AsyncMock()) as mount:
            result = await asyncio.wait_for(bridge.run_warm_sessions(args, Server, 'phone', stop, make), 2)
        self.assertEqual(result, 0)
        self.assertEqual(calls, ['open','close']*3)
        self.assertEqual(len(set(epochs)), 3)
        self.assertEqual(live, 0)
        self.assertEqual([c.kwargs['expected'] for c in select.await_args_list], ['phone','phone'])
        mount.assert_not_awaited()

    async def test_tunnel_failure_uses_cold_fallback(self):
        args = types.SimpleNamespace(status_file=None, parent=0, port=0, rctl=False)
        tunnel = types.SimpleNamespace(aopen=AsyncMock(side_effect=RuntimeError('service unavailable')), aclose=AsyncMock())
        with patch.object(bridge, 'scan_usb_serials', new=AsyncMock(return_value={'phone'})), \
             patch.object(bridge, 'select_usb', new=AsyncMock()) as select:
            result = await bridge.run_warm_sessions(args, FakeServer, 'phone', asyncio.Event(), lambda _: tunnel)
        self.assertEqual(result, bridge.WARM_FALLBACK)
        select.assert_not_awaited()
        tunnel.aclose.assert_awaited_once()

    async def test_cleanup_error_never_opens_a_second_tunnel(self):
        args = types.SimpleNamespace(status_file=None, parent=0, port=0, rctl=False)
        tunnel = types.SimpleNamespace(aopen=AsyncMock(return_value=types.SimpleNamespace(udid='phone')),
                                       aclose=AsyncMock(side_effect=RuntimeError('cleanup failed')))
        class Server:
            def __init__(self, *args, **kwargs):
                self._device_disconnected = asyncio.Event()
            async def serve(self):
                self._device_disconnected.set()
        with patch.object(bridge, 'select_usb', new=AsyncMock()) as select:
            result = await bridge.run_warm_sessions(args, Server, 'phone', asyncio.Event(), lambda _: tunnel)
        self.assertEqual(result, bridge.WARM_FALLBACK)
        select.assert_not_awaited()
        tunnel.aopen.assert_awaited_once()

    async def test_mismatched_tunnel_identity_rejected_before_server(self):
        args = types.SimpleNamespace(status_file=None, parent=0, port=0, rctl=False)
        tunnel = types.SimpleNamespace(aopen=AsyncMock(return_value=types.SimpleNamespace(udid='other')), aclose=AsyncMock())
        created = []
        with patch.object(bridge, 'scan_usb_serials', new=AsyncMock(return_value={'phone'})):
            result = await bridge.run_warm_sessions(args, lambda *a, **k: created.append(True),
                                                    'phone', asyncio.Event(), lambda _: tunnel)
        self.assertEqual(result, bridge.WARM_FALLBACK)
        self.assertEqual(created, [])
        tunnel.aclose.assert_awaited_once()

    async def test_session_token_rejects_previous_epoch_even_on_reused_port(self):
        class Patched(FakeServer):
            pass
        module = types.ModuleType('warm_auth_fixture')
        module.__dict__.update(asyncio=asyncio, _respond=_respond)
        module.ScreenStreamServer = Patched
        bridge.install_patch(module, 'secret', 8766)
        server = Patched()
        server._native_epoch = 'new'
        def headers(token):
            return {'host':'127.0.0.1:8766', 'x-mirror-token':token}
        self.assertIn(b'403', server._refuse_request(headers('secret:old')))
        self.assertIn(b'403', server._refuse_request(headers('secret')))
        self.assertIsNone(server._refuse_request(headers('secret:new')))

    async def test_status_does_not_expose_target_identity(self):
        with tempfile.TemporaryDirectory() as folder:
            status = str(Path(folder)/'status.json')
            bridge.remember_target(status, 'private-serial')
            bridge.setup_status(status, 'stream', 'ready', 12345, 'new')
            data = json.loads(Path(status).read_text())
            self.assertEqual(data, {'state':'stream','message':'ready','port':12345,'session':'new'})
            self.assertEqual((Path(folder)/'target').read_text(), 'private-serial')
            self.assertEqual((Path(folder)/'target').stat().st_mode & 0o777, 0o600)

    def test_normalized_serial_presence(self):
        self.assertFalse(bridge.USBPresence('AA-BB').absent({'aabb'}))
