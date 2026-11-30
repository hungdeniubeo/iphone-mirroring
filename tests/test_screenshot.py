"""Screenshot regression tests: real authenticated route, fake paired iPhone I/O."""
import asyncio
import struct
import types
import unittest
import zlib
from unittest.mock import patch
from test_bridge import bridge, FakeServer, _respond


def png(width=2, height=3):
    # A real tiny RGB PNG for the success path.
    def chunk(kind, value):
        return struct.pack('>I', len(value)) + kind + value + struct.pack('>I', zlib.crc32(kind+value))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress((b'\0' + b'\0' * (width*3)) * height)) + chunk(b'IEND', b''))


def header(w, h):
    return b'\x89PNG\r\n\x1a\n\0\0\0\rIHDR' + struct.pack('>II', w, h) + b'\0'*9


class Capture(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.device = FakeServer()
        self.device._rsd = object()
        self.device._native_capture_lock = asyncio.Lock()

    async def test_device_original_bytes(self):
        data=png()
        with patch.object(bridge,'capture_device_png',return_value=data) as capture:
            self.assertEqual(await bridge.capture_screenshot(self.device),(200,data))
            capture.assert_awaited_once_with(self.device._rsd)

    async def test_offline(self):
        self.device._device_disconnected.set()
        with patch.object(bridge,'capture_device_png',return_value=png()) as capture:
            self.assertEqual((await bridge.capture_screenshot(self.device))[0],503)
            capture.assert_not_awaited()

    async def test_no_service(self):
        self.device._active_service=None
        self.assertEqual((await bridge.capture_screenshot(self.device))[0],503)

    async def test_invalid_payload(self):
        with patch.object(bridge,'capture_device_png',return_value=b'not png'):
            self.assertEqual((await bridge.capture_screenshot(self.device))[0],503)

    async def test_reconnect_invalidates_capture(self):
        async def capture(_):
            self.device._active_session_id+=1
            return png()
        with patch.object(bridge,'capture_device_png',side_effect=capture):
            self.assertEqual((await bridge.capture_screenshot(self.device))[0],503)

    async def test_disconnect_during_capture(self):
        async def capture(_):
            self.device._device_disconnected.set()
            return png()
        with patch.object(bridge,'capture_device_png',side_effect=capture):
            self.assertEqual((await bridge.capture_screenshot(self.device))[0],503)

    async def test_error_releases_lock(self):
        with patch.object(bridge,'capture_device_png',side_effect=RuntimeError('private info')):
            self.assertEqual(await bridge.capture_screenshot(self.device),(503,b'screenshot unavailable on this device'))
            self.assertFalse(self.device._native_capture_lock.locked())

    async def test_timeout(self):
        async def capture(_):
            await asyncio.sleep(10)
        with patch.object(bridge,'capture_device_png',side_effect=capture):
            self.assertEqual((await bridge.capture_screenshot(self.device,timeout=.01))[0],503)
            self.assertFalse(self.device._native_capture_lock.locked())

    async def test_parallel_rejected_input_independent(self):
        started=asyncio.Event();finish=asyncio.Event()
        async def capture(_):
            started.set();await finish.wait();return png()
        with patch.object(bridge,'capture_device_png',side_effect=capture):
            task=asyncio.create_task(bridge.capture_screenshot(self.device))
            await asyncio.wait_for(started.wait(),1)
            try:
                self.assertEqual((await bridge.capture_screenshot(self.device))[0],409)
                self.assertEqual((await asyncio.wait_for(bridge.dispatch_job(self.device,b'{"op":"button","name":"home"}'),1))[0],200)
            finally:
                finish.set()
                self.assertEqual((await task)[0],200)

    async def test_cancel_releases_lock(self):
        started=asyncio.Event()
        async def capture(_):
            started.set();await asyncio.sleep(100)
        with patch.object(bridge,'capture_device_png',side_effect=capture):
            task=asyncio.create_task(bridge.capture_screenshot(self.device))
            await asyncio.wait_for(started.wait(),1);task.cancel()
            with self.assertRaises(asyncio.CancelledError):await task
            self.assertFalse(self.device._native_capture_lock.locked())

    async def test_actual_http_route(self):
        class Patched(FakeServer):pass
        module=types.ModuleType('fixture_capture');module.__dict__.update(asyncio=asyncio,_respond=_respond);module.ScreenStreamServer=Patched
        bridge.install_patch(module,'secret',8766)
        device=Patched();device._rsd=self.device._rsd
        server=await asyncio.start_server(device._serve_connection,'127.0.0.1',0)
        port=server.sockets[0].getsockname()[1]
        async def request(token='secret',method='POST',body=b'',origin=False,extra=''):
            reader,writer=await asyncio.open_connection('127.0.0.1',port)
            head=f'{method} /native-screenshot HTTP/1.1\r\nHost: 127.0.0.1:8766\r\nX-Mirror-Token: {token}\r\nConnection: close\r\nContent-Length: {len(body)}\r\n'
            if origin:head+='Origin: null\r\n'
            writer.write((head+extra+'\r\n').encode()+body);await writer.drain()
            result=await asyncio.wait_for(reader.read(),2);writer.close();await writer.wait_closed();return result
        data=png()
        with patch.object(bridge,'capture_device_png',return_value=data) as capture:
            async with server:
                self.assertIn(b'403 Forbidden',await request(token='wrong'))
                self.assertIn(b'403 Forbidden',await request(origin=True))
                self.assertIn(b'400 Bad Request',await request(method='GET'))
                self.assertIn(b'400 Bad Request',await request(body=b'{}'))
                self.assertIn(b'400 Bad Request',await request(extra='Transfer-Encoding: chunked\r\n'))
                self.assertEqual(capture.await_count,0)
                response=await request()
                h,b=response.split(b'\r\n\r\n',1)
                self.assertIn(b'200 OK',h);self.assertIn(b'Content-Type: image/png',h);self.assertIn(b'Cache-Control: no-store',h)
                self.assertEqual(b,data);self.assertEqual(capture.await_count,1)
                device._device_disconnected.set()
                self.assertIn(b'503 Device Not Ready',await request())
                self.assertEqual(capture.await_count,1)


class Format(unittest.TestCase):
    def test_valid(self):self.assertTrue(bridge.valid_screenshot(png()))
    def test_truncated(self):self.assertFalse(bridge.valid_screenshot(png()[:32]))
    def test_non_bytes(self):self.assertFalse(bridge.valid_screenshot(bytearray(png())))
    def test_wrong_signature(self):self.assertFalse(bridge.valid_screenshot(b'X'+png()[1:]))
    def test_wrong_chunk(self):self.assertFalse(bridge.valid_screenshot(png()[:12]+b'IDAT'+png()[16:]))
    def test_zero_width(self):self.assertFalse(bridge.valid_screenshot(header(0,1)))
    def test_zero_height(self):self.assertFalse(bridge.valid_screenshot(header(1,0)))
    def test_huge_width(self):self.assertFalse(bridge.valid_screenshot(header(16385,1)))
    def test_huge_height(self):self.assertFalse(bridge.valid_screenshot(header(1,16385)))
    def test_huge_pixel_count(self):self.assertFalse(bridge.valid_screenshot(header(10000,10000)))
    def test_max_bytes(self):
        with patch.object(bridge,'MAX_SCREENSHOT',33):self.assertFalse(bridge.valid_screenshot(png()))
