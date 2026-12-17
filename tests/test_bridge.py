import asyncio
import contextlib
import importlib.util
import json
import logging
import tempfile
import pathlib
import sys
import types
import unittest
from unittest.mock import AsyncMock,patch

path=pathlib.Path(__file__).resolve().parents[1]/'bridge.py'
spec=importlib.util.spec_from_file_location('bridge',path)
bridge=importlib.util.module_from_spec(spec);spec.loader.exec_module(bridge)

# Exact structural anchors from pinned source, not a copy of the package.
# This exercises the source patch and actual asyncio HTTP input route. The
# real package check still runs on the user's Mac before compilation.
def _respond(writer,status,body=b''):
    writer.write(b'HTTP/1.1 '+status+b'\r\nContent-Length: '+str(len(body)).encode()+b'\r\nConnection: close\r\n\r\n'+body)

class FakeServer:
    def __init__(self):
        self._device_disconnected=asyncio.Event();self._active_service=object();self._active_session_id=1
        self._native_lock=asyncio.Lock();self._native_clip_lock=asyncio.Lock();self._native_touch=None;self._native_hid_ms=0
        self.calls=[];self.fail=False;self.clip='';self._hid_queue=asyncio.Queue()
    async def _handle_touch(self,body):
        self.calls.append(('touch',json.loads(body)));return 200,b'ok'
    async def _handle_key(self,body):
        self.calls.append(('key',json.loads(body)['usages']));return 200,b'ok'
    async def _handle_button(self,body):
        self.calls.append(('button',json.loads(body)));return 200,b'ok'
    async def _ensure_keyboard(self):pass
    async def _clipboard_set(self,*,text):
        self.calls.append(('clipboard',text))
        if self.fail:raise RuntimeError('failed')
        self.clip=text
    async def serve(self):pass
    def _refuse_request(self,headers):return None
    async def _read_body(self,reader,headers,limit=65536):return await reader.readexactly(min(limit,int(headers['content-length'])))
    async def _serve_connection(self,reader,writer):
        while True:
            line=await reader.readline()
            if not line:writer.close();return
            method,path,_=line.decode().strip().split(' ')
            headers={}
            while True:
                l=await reader.readline()
                if l==b'\r\n':break
                k,v=l.decode().split(':',1);headers[k.lower()]=v.strip()
            refusal=self._refuse_request(headers)
            if refusal is not None:writer.write(refusal);await writer.drain();writer.close();return
            if method == "POST" and path in ("/touch", "/button", "/key"):
                body = await self._read_body(reader, headers)
                self._hid_queue.put_nowait((path,body))
                continue
            # Anything else falls through
            break
        if path == "/audio.bin":
            queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=64)
            return
        queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=64)
        queue.put_nowait(self._init_sequence)
        try:
            while True:
                msg = await queue.get()
                writer.write(f"{len(msg):x}\r\n".encode() + msg + b"\r\n")
                await writer.drain()
        except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):
            pass

class Tests(unittest.IsolatedAsyncioTestCase):
    async def test_paste_and_failure(self):
        s=FakeServer();text='Tiếng Việt 😃\nĐồng bộ'
        code,_=await bridge.dispatch_job(s,bridge.encode({'op':'paste','text':text}))
        self.assertEqual(code,200);self.assertEqual(s.clip,text)
        self.assertEqual(s.calls,[('clipboard',text),('key',[227]),('key',[227,25]),('key',[])])
        s.calls.clear();s.fail=True
        code,_=await bridge.dispatch_job(s,bridge.encode({'op':'paste','text':'new'}))
        self.assertEqual(code,503);self.assertEqual(s.calls,[('clipboard','new')])
    async def test_copy_capture_returns_new_text(self):
        s=FakeServer()
        with patch.object(bridge,'read_clipboard_snapshot',new=AsyncMock(side_effect=[(('n',1),'old'),(('n',2),'Tiếng Việt 😃')])):
            code,data=await bridge.dispatch_job(s,bridge.encode({'op':'copy','capture':True}))
        self.assertEqual(code,200)
        self.assertEqual(json.loads(data),{'text':'Tiếng Việt 😃'})
        self.assertEqual(s.calls,[('key',[227]),('key',[227,6]),('key',[])])

    async def test_copy_capture_does_not_return_stale_text(self):
        s=FakeServer()
        with patch.object(bridge,'read_clipboard_snapshot',new=AsyncMock(return_value=(None,'old'))):
            code,data=await bridge.dispatch_job(s,bridge.encode({'op':'copy','capture':True}))
        self.assertEqual(code,200)
        self.assertEqual(json.loads(data),{'text':None})

    async def test_copy_capture_invalid_flag(self):
        s=FakeServer()
        self.assertEqual((await bridge.dispatch_job(s,bridge.encode({'op':'copy','capture':'yes'})))[0],400)
        self.assertEqual(s.calls,[])

    async def test_touch_edges_and_release(self):
        s=FakeServer()
        for x in (0,1234,65535):
            code,_=await bridge.dispatch_job(s,bridge.encode({'op':'touch','type':'contact','x':x,'y':123}))
            self.assertEqual(code,200)
        await bridge.dispatch_job(s,b'{"op":"release-all"}')
        self.assertEqual(s.calls[-2],('touch',{'type':'release','x':65535,'y':123}));self.assertEqual(s.calls[-1],('key',[]))
        self.assertIsNone(s._native_touch)
        self.assertEqual((await bridge.dispatch_job(s,b'{"op":"touch","type":"contact","x":-1,"y":1}'))[0],400)
        s._device_disconnected.set();self.assertEqual((await bridge.dispatch_job(s,b'{"op":"copy"}'))[0],503)
    async def test_background_clipboard_does_not_block_touch(self):
        s=FakeServer();started=asyncio.Event();release=asyncio.Event()
        async def slow(*,text):
            started.set();await release.wait();s.clip=text
        s._clipboard_set=slow
        job=asyncio.create_task(bridge.dispatch_job(s,b'{"op":"clipboard-set","text":"abc"}'))
        await started.wait()
        code,_=await asyncio.wait_for(bridge.dispatch_job(s,b'{"op":"touch","type":"contact","x":100,"y":200}'),.2)
        self.assertEqual(code,200);self.assertFalse(job.done())
        release.set();self.assertEqual((await job)[0],200)
    async def test_serialization(self):
        s=FakeServer();await asyncio.gather(bridge.dispatch_job(s,b'{"op":"paste","text":"abc"}'),bridge.dispatch_job(s,b'{"op":"button","name":"home"}'))
        self.assertEqual(s.calls[-1][0],'button');self.assertEqual(s.calls[-2],('key',[]))
    async def test_queued_input_rejected_after_session_change(self):
        s=FakeServer()
        await s._native_lock.acquire()
        job=asyncio.create_task(bridge.dispatch_job(s,b'{"op":"button","name":"home"}'))
        await asyncio.sleep(0)
        s._active_session_id=2;s._native_lock.release()
        self.assertEqual((await job)[0],503)
        self.assertEqual(s.calls,[])
        self.assertEqual((await bridge.dispatch_job(s,b'{"op":"release-all"}'))[0],200)

    async def test_inflight_input_cannot_ack_new_session(self):
        s=FakeServer()
        async def changed(body):
            s.calls.append(('button',json.loads(body)))
            s._active_session_id=2
            return 200,b'ok'
        s._handle_button=changed
        self.assertEqual((await bridge.dispatch_job(s,b'{"op":"button","name":"home"}'))[0],503)
        self.assertEqual(len(s.calls),1)  # no replay

    async def test_system_panel_points(self):
        for rotation in (0,90,180,270):
            s=FakeServer();s._display_rotation=rotation
            with patch.object(bridge.asyncio,'sleep',new=AsyncMock()):
                code,_=await bridge.dispatch_job(s,bridge.encode({'op':'system-panel','name':'control-center','rotation':rotation}))
            self.assertEqual(code,200)
            touches=[v for k,v in s.calls if k=='touch']
            self.assertEqual(len(touches),14)
            self.assertTrue(all(v['type']=='contact' for v in touches[:-1]))
            self.assertEqual(touches[-1],dict(touches[-2],type='release'))
            self.assertIsNone(s._native_touch)
            start=bridge.panel_points('control-center',rotation)[0]
            expected={0:(61603,0),90:(0,3932),180:(3932,65535),270:(65535,61603)}[rotation]
            self.assertEqual(start,expected)

    async def test_system_panel_legacy_and_notification_edges(self):
        n=bridge.panel_points('notifications',0)
        c=bridge.panel_points('control-center',0)
        old=bridge.panel_points('control-center-home-button',0)
        self.assertEqual(n[0][1],0);self.assertLess(n[0][0],c[0][0])
        self.assertEqual(old[0][1],65535);self.assertLess(old[-1][1],old[0][1])
        self.assertGreater(c[-1][1],c[0][1])

    async def test_pre_rotated_video_uses_separate_orientation_fence(self):
        s=FakeServer();s._display_rotation=90
        data={'op':'system-panel','name':'notifications','rotation':90,'touchRotation':0}
        with patch.object(bridge.asyncio,'sleep',new=AsyncMock()):
            code,_=await bridge.dispatch_job(s,bridge.encode(data))
        self.assertEqual(code,200)
        touches=[v for k,v in s.calls if k=='touch']
        self.assertEqual((touches[0]['x'],touches[0]['y']),bridge.panel_points('notifications',0)[0])
        self.assertEqual(touches[-1]['type'],'release')
        self.assertIsNone(s._native_touch)

    async def test_app_switcher_swipes_then_pauses_before_release(self):
        for rotation in (0,90,180,270):
            s=FakeServer();s._display_rotation=rotation
            with patch.object(bridge.asyncio,'sleep',new=AsyncMock()) as delay:
                code,_=await bridge.dispatch_job(s,bridge.encode({'op':'system-panel','name':'app-switcher','rotation':rotation}))
            self.assertEqual(code,200)
            touches=[v for k,v in s.calls if k=='touch']
            self.assertEqual(len(touches),22)
            self.assertEqual((touches[0]['x'],touches[0]['y']),bridge.panel_points('app-switcher',rotation)[0])
            self.assertTrue(all(v==touches[-2] for v in touches[-9:-1]))
            self.assertEqual(touches[-1],dict(touches[-2],type='release'))
            self.assertEqual([x.args for x in delay.await_args_list[-8:]],[(.075,)]*8)
            self.assertIsNone(s._native_touch)
        points=bridge.panel_points('app-switcher',0)
        self.assertEqual(points[0],(32768,round(.995*65535)))
        self.assertEqual(points[-1],(32768,round(.48*65535)))

    async def test_app_switcher_orientation_change_during_hold_releases(self):
        s=FakeServer();s._display_rotation=0
        async def delay(seconds):
            if seconds==.075:s._display_rotation=90
        with patch.object(bridge.asyncio,'sleep',side_effect=delay):
            code,_=await bridge.dispatch_job(s,bridge.encode({'op':'system-panel','name':'app-switcher','rotation':0}))
        self.assertEqual(code,503)
        self.assertEqual(s.calls[-1],('key',[]))
        self.assertIsNone(s._native_touch)
        self.assertEqual([v for k,v in s.calls if k=='touch'][-1]['type'],'release')

    async def test_double_home_switcher(self):
        s=FakeServer()
        with patch.object(bridge.asyncio,'sleep',new=AsyncMock()) as delay:
            self.assertEqual((await bridge.dispatch_job(s,b'{"op":"app-switcher-home"}'))[0],200)
        self.assertEqual(s.calls,[('key',[]),('button',{'name':'home','state':'press'}),('button',{'name':'home','state':'press'})])
        delay.assert_awaited_once_with(.12)

    async def test_restart_requires_confirmation_and_live_session(self):
        s=FakeServer()
        with patch.object(bridge,'restart_connected_iphone',new=AsyncMock()) as restart:
            for body in (b'{"op":"restart-device"}',b'{"op":"restart-device","confirm":1}',b'{"op":"restart-device","confirm":false}',b'{"op":"restart-device","confirm":true,"serial":"other"}'):
                self.assertEqual((await bridge.dispatch_job(s,body))[0],400)
            restart.assert_not_awaited()
            s._device_disconnected.set()
            self.assertEqual((await bridge.dispatch_job(s,b'{"op":"restart-device","confirm":true}'))[0],503)
            restart.assert_not_awaited()

    async def test_restart_acknowledged_only_once(self):
        s=FakeServer()
        async def reboot(server,alive):
            self.assertTrue(alive())
            server._device_disconnected.set()
        with patch.object(bridge,'restart_connected_iphone',new=AsyncMock(side_effect=reboot)) as restart:
            self.assertEqual(await bridge.dispatch_job(s,b'{"op":"restart-device","confirm":true}'),(200,b'restart acknowledged'))
            restart.assert_awaited_once()

    async def test_restart_refusal_preserves_input(self):
        s=FakeServer()
        with patch.object(bridge,'restart_connected_iphone',new=AsyncMock(side_effect=RuntimeError('unavailable'))) as restart:
            self.assertEqual((await bridge.dispatch_job(s,b'{"op":"restart-device","confirm":true}'))[0],422)
            restart.assert_awaited_once()
        self.assertEqual((await bridge.dispatch_job(s,b'{"op":"button","name":"home"}'))[0],200)

    async def test_system_action_bad_requests_and_stale_orientation(self):
        s=FakeServer();s._display_rotation=90
        for data in ({'op':'system-panel','name':'other','rotation':0},
                     {'op':'system-panel','name':'notifications','rotation':True},
                     {'op':'system-panel','name':'notifications','rotation':0,'touchRotation':45},
                     {'op':'system-panel','name':'notifications','rotation':0,'touchRotation':True},
                     {'op':'open-settings','bundle':'other'}):
            self.assertEqual((await bridge.dispatch_job(s,bridge.encode(data)))[0],400)
        self.assertEqual((await bridge.dispatch_job(s,bridge.encode({'op':'system-panel','name':'notifications','rotation':0})))[0],422)
        self.assertEqual(s.calls,[])

    async def test_settings_launch_refusal_and_success(self):
        s=FakeServer()
        with patch.object(bridge,'open_settings_app',new=AsyncMock()) as launch:
            self.assertEqual((await bridge.dispatch_job(s,b'{"op":"open-settings"}'))[0],200)
            launch.assert_awaited_once_with(s)
            launch.side_effect=RuntimeError('unsupported')
            self.assertEqual((await bridge.dispatch_job(s,b'{"op":"open-settings"}'))[0],422)
        self.assertEqual((await bridge.dispatch_job(s,b'{"op":"button","name":"home"}'))[0],200)

    async def test_system_panel_rotation_change_releases(self):
        s=FakeServer();s._display_rotation=0
        original=s._handle_touch
        async def changed(body):
            result=await original(body);s._display_rotation=90;return result
        s._handle_touch=changed
        with patch.object(bridge.asyncio,'sleep',new=AsyncMock()):
            code,_=await bridge.dispatch_job(s,bridge.encode({'op':'system-panel','name':'notifications','rotation':0}))
        self.assertEqual(code,503)
        self.assertIsNone(s._native_touch)
        self.assertEqual([v['type'] for k,v in s.calls if k=='touch'],['contact','release'])

    async def test_quiet_quality_single_refresh_after_motion(self):
        policy=bridge.QuietQualityRecovery()
        self.assertFalse(policy.observe(100,0,0))
        self.assertFalse(policy.observe(101,250000,0))
        self.assertFalse(policy.observe(102,0,0))
        self.assertFalse(policy.observe(103.7,0,0))
        self.assertTrue(policy.observe(104,0,0))
        for t in range(105,140):
            self.assertFalse(policy.observe(t,0,0))

    async def test_quiet_quality_ignores_motion_and_existing_recovery(self):
        policy=bridge.QuietQualityRecovery()
        for t in range(100,110):
            self.assertFalse(policy.observe(t,250000,0))
        self.assertFalse(policy.observe(110,0,0))
        self.assertFalse(policy.observe(112,0,111))
        self.assertFalse(policy.observe(130,0,111))
        self.assertFalse(policy.observe(131,250000,130))
        self.assertFalse(policy.observe(132,0,130))
        self.assertFalse(policy.observe(134,0,130))
        self.assertTrue(policy.observe(135,0,130))
        policy.reset()
        self.assertFalse(policy.observe(200,0,0))

    async def test_native_queue_preserves_control_on_overflow(self):
        def msg(kind, data=b"x"):
            return (1+len(data)).to_bytes(4,"big")+bytes([kind])+data
        q=bridge.NativeMediaQueue()
        q.put_nowait(msg(3,b"codec"));q.put_nowait(msg(4,b"rotation"))
        for _ in range(14):q.put_nowait(msg(1))
        self.assertTrue(q.full())
        while not q.empty():q.get_nowait()
        q.put_nowait(msg(0,b"key"))
        self.assertEqual(await q.get(),msg(3,b"codec"))
        self.assertEqual(await q.get(),msg(4,b"rotation"))
        self.assertEqual(await q.get(),msg(0,b"key"))
        self.assertFalse(q.full())
        q.put_nowait(msg(1))
        t,record=q.items.popleft();q.items.append((t-1,record))
        self.assertTrue(q.full())
    async def test_native_queue_wakes_and_new_control_supersedes_old(self):
        q=bridge.NativeMediaQueue()
        future=asyncio.create_task(q.get());await asyncio.sleep(0)
        key=b"\x00\x00\x00\x01\x00"
        q.put_nowait(key);self.assertEqual(await asyncio.wait_for(future,.1),key)
        old=b"\x00\x00\x00\x02\x04a";new=b"\x00\x00\x00\x02\x04b"
        q.put_nowait(old);q.get_nowait();q.put_nowait(new)
        self.assertEqual(await q.get(),new)
    async def test_media_fast_path_preserves_recovered_controls(self):
        q=bridge.NativeMediaQueue()
        control=b"\x00\x00\x00\x02\x04a"
        key=b"\x00\x00\x00\x02\x00b"
        q.put_nowait(control);q.get_nowait();q.put_nowait(key)
        reader=types.SimpleNamespace(at_eof=lambda:False)
        writer=types.SimpleNamespace(is_closing=lambda:False)
        with patch.object(bridge.asyncio,'wait_for',side_effect=AssertionError('ready queue installed a timeout')):
            self.assertEqual(await bridge.media_next(q,reader,writer),control)
            self.assertEqual(await bridge.media_next(q,reader,writer),key)
            audio=asyncio.Queue();audio.put_nowait(b'pcm')
            self.assertEqual(await bridge.audio_next(audio,reader,writer),b'pcm')
        pending=asyncio.create_task(bridge.media_next(q,reader,writer))
        await asyncio.sleep(0);q.put_nowait(key)
        self.assertEqual(await asyncio.wait_for(pending,.2),key)
        self.assertIsNone(await bridge.media_next(q,types.SimpleNamespace(at_eof=lambda:True),writer))

    async def test_media_vectored_http_chunk_matches_wire_bytes(self):
        payloads=[b"\x00\x00\x00\x01\x06",b"\x00\x00\x00\x02\x00a",b'v'*600000]
        expected=b''.join(f"{len(p):x}\r\n".encode()+p+b"\r\n" for p in payloads)
        async def send(reader,writer):
            try:
                for payload in payloads:
                    bridge.write_media_chunk(writer,payload)
                    await writer.drain()
            finally:
                writer.close();await writer.wait_closed()
        server=await asyncio.start_server(send,'127.0.0.1',0)
        async with server:
            r,w=await asyncio.open_connection('127.0.0.1',server.sockets[0].getsockname()[1])
            try:
                self.assertEqual(await asyncio.wait_for(r.read(),2),expected)
            finally:
                w.close();await w.wait_closed()

    async def test_usb_presence_debounces_and_ignores_scan_errors(self):
        p=bridge.USBPresence('PHONE')
        for sample in (set(), {'phone'}, set(), None, set()):
            self.assertFalse(p.absent(sample))
        self.assertTrue(p.absent({'other'}))
        self.assertFalse(p.absent({'phone'}))

    async def test_usb_watcher_reports_confirmed_detach(self):
        s=FakeServer();s._broadcast_device_silent=lambda value:s.calls.append(('silent',value))
        scan=AsyncMock(side_effect=[set(), {'phone'}, RuntimeError('mux busy'), set(), set()])
        with patch.object(bridge,'setup_status') as status:
            await bridge.watch_usb_presence(s,'phone','unused',scan=scan,interval=0.001)
        self.assertEqual(scan.await_count,5)
        self.assertTrue(s._device_disconnected.is_set())
        self.assertEqual(s.calls,[('silent',True)])
        self.assertEqual(status.call_args.args[1],'usb-lost')
        self.assertEqual(status.call_args.kwargs['phase'],'usb-absent')

    async def test_tunnel_loss_does_not_claim_usb_absence(self):
        server=FakeServer()
        with patch.object(bridge,'setup_status') as status:
            bridge.mark_tunnel_lost(server,'unused','USB tunnel transport interrupted')
        self.assertEqual(status.call_args.kwargs['phase'],'interrupted')

    async def test_usb_status_distinguishes_absent_seen_and_probe_error(self):
        scan=AsyncMock(side_effect=[{'other'},OSError('mux busy'),{'phone'},{'phone'}])
        with patch.object(bridge,'setup_status') as status:
            self.assertEqual(await bridge.select_usb('unused',expected='phone',scan=scan,interval=0),'phone')
        self.assertEqual([entry.kwargs['phase'] for entry in status.call_args_list],['usb-absent',None,'usb-seen'])

    async def test_usb_select_requires_two_stable_scans_and_same_device(self):
        scan=AsyncMock(side_effect=[{'other'},{'phone'},{'other'}, {'phone'},RuntimeError('mux busy'),{'phone'},{'phone'}])
        self.assertEqual(await bridge.select_usb(expected='phone',scan=scan,interval=0),'phone')
        self.assertEqual(scan.await_count,7)

    async def test_usb_select_known_target_among_other_devices_and_aliases(self):
        scan=AsyncMock(side_effect=[{'other'},{'AA-BB','other'},{'aabb','third'}])
        self.assertEqual(await bridge.select_usb(expected='aa-bb',scan=scan,interval=0),'aabb')
        self.assertEqual(scan.await_count,3)

    async def test_usb_select_initial_connection_never_guesses_among_devices(self):
        scan=AsyncMock(side_effect=[{'one','two'},{'one'},{'one','two'},{'AA-BB','aabb'},{'aabb'}])
        self.assertEqual(await bridge.select_usb(scan=scan,interval=0),'aabb')
        self.assertEqual(scan.await_count,5)

    async def test_usb_setup_recovers_after_detach_and_transient_failure(self):
        args=types.SimpleNamespace(status_file=None)
        select=AsyncMock(return_value='phone');mount=AsyncMock(side_effect=['detached','retry','ready'])
        with patch.object(bridge,'select_usb',select),patch.object(bridge,'prepare_ddi',mount),patch.object(bridge.asyncio,'sleep',new=AsyncMock()):
            self.assertEqual(await bridge.prepare_usb(args),'phone')
        self.assertEqual([c.kwargs['expected'] for c in select.await_args_list],[None,'phone','phone'])
        self.assertEqual(mount.await_count,3)

    async def test_usb_setup_blocks_actionable_or_persistent_failures(self):
        args=types.SimpleNamespace(status_file=None)
        for results in (['developer-mode'],['retry']*3):
            mount=AsyncMock(side_effect=results)
            with patch.object(bridge,'select_usb',new=AsyncMock(return_value='phone')),patch.object(bridge,'prepare_ddi',mount),patch.object(bridge.asyncio,'sleep',new=AsyncMock()):
                self.assertIsNone(await bridge.prepare_usb(args))
            self.assertEqual(mount.await_count,len(results))

    async def test_usb_mount_classifies_missing_phone(self):
        with patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value=set())) as scan:
            self.assertEqual(await bridge.classify_mount_result('phone','Developer Mode is disabled'),'developer-mode')
            scan.assert_not_awaited()
            self.assertEqual(await bridge.classify_mount_result('phone','connection closed'),'detached')
        with patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value={'PHONE'})):
            self.assertEqual(await bridge.classify_mount_result('phone','connection closed'),'retry')

    async def test_dynamic_listener_publishes_actual_port_and_authenticates(self):
        class Patched(FakeServer):
            async def serve(self):
                ssl_ctx = None
                http_server = await asyncio.start_server(
                    self._serve_connection,
                    '127.0.0.1',
                    self._http_port,
                    ssl=ssl_ctx,
                )
                watchdog = None
                async with http_server:
                    await self._device_disconnected.wait()
        module=types.ModuleType('dynamic_fixture');module.__dict__.update(asyncio=asyncio,_respond=_respond);module.ScreenStreamServer=Patched
        with tempfile.TemporaryDirectory() as folder:
            status=str(pathlib.Path(folder)/'status.json')
            occupied=await asyncio.start_server(lambda r,w:w.close(),'127.0.0.1',0)
            async with occupied:
                # Simulate an occupied previous bridge port. No check-then-bind race.
                bridge.install_patch(module,'test-secret',0,status_file=status)
                s=Patched();s._broadcast_device_silent=lambda _:None
                with patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value=set())):
                    task=asyncio.create_task(s.serve())
                    try:
                        for _ in range(100):
                            if pathlib.Path(status).exists():break
                            await asyncio.sleep(.01)
                        info=json.loads(pathlib.Path(status).read_text())
                        port=info['port'];self.assertEqual(info['state'],'stream')
                        self.assertNotEqual(port,occupied.sockets[0].getsockname()[1])
                        async def request(host,token):
                            r,w=await asyncio.open_connection('127.0.0.1',port)
                            body=b'{"op":"button","name":"home"}'
                            try:
                                w.write(f'POST /native-input HTTP/1.1\r\nHost: {host}\r\nX-Mirror-Token: {token}\r\nConnection: close\r\nContent-Length: {len(body)}\r\n\r\n'.encode()+body)
                                await w.drain();return await asyncio.wait_for(r.read(),1)
                            finally:
                                w.close();await w.wait_closed()
                        self.assertIn(b'403',await request('127.0.0.1:8766' if port!=8766 else '127.0.0.1:8765','test-secret'))
                        self.assertIn(b'403',await request(f'127.0.0.1:{port}','wrong'))
                        self.assertIn(b'200 OK',await request(f'127.0.0.1:{port}','test-secret'))
                    finally:
                        s._device_disconnected.set();await asyncio.wait_for(task,2)

    async def test_confirmed_tunnel_log_signals_loss_not_ordinary_stall(self):
        s=FakeServer();s._broadcast_device_silent=lambda x:s.calls.append(('silent',x))
        with tempfile.TemporaryDirectory() as folder:
            path=str(pathlib.Path(folder)/'status.json')
            handler=bridge.TunnelLossHandler(asyncio.get_running_loop(),lambda:bridge.mark_tunnel_lost(s,path))
            def emit(message,name='pymobiledevice3.remote.userspace_tunnel'):
                handler.emit(logging.LogRecord(name,logging.WARNING,'fixture',1,message,(),None))
            emit('ordinary video stall');await asyncio.sleep(0)
            self.assertFalse(s._device_disconnected.is_set())
            emit('userspace tunnel transport closed (device disconnected?); tearing down','unrelated');await asyncio.sleep(0)
            self.assertFalse(s._device_disconnected.is_set())
            emit('userspace tunnel transport closed (device disconnected?); tearing down');await asyncio.sleep(0)
            self.assertTrue(s._device_disconnected.is_set())
            self.assertEqual(s.calls,[('silent',True)])
            self.assertEqual(json.loads(pathlib.Path(path).read_text())['state'],'usb-lost')
            bridge.mark_tunnel_lost(s,path);self.assertEqual(len(s.calls),1)

    async def test_empty_key_report_does_not_attach_virtual_keyboard(self):
        s=FakeServer();s._kb_service_id=None
        original=AsyncMock(return_value=(200,b'ok'))
        self.assertEqual(await bridge.keyboard_report(s,b'{"usages":[]}',original),(200,b'ok'))
        original.assert_not_awaited()
        self.assertIsNone(getattr(s,'_native_keyboard_idle',None))

    async def test_keyboard_idle_cleanup_and_session_fence(self):
        s=FakeServer();s._kb_service_id=9;s._stop_hid=AsyncMock()
        await bridge.retire_idle_keyboard(s,1,9,delay=0)
        s._stop_hid.assert_awaited_once()
        s._stop_hid.reset_mock();s._active_session_id=2
        await bridge.retire_idle_keyboard(s,1,9,delay=0)
        s._stop_hid.assert_not_awaited()
        s._active_session_id=1;s._native_touch=(1,2)
        task=asyncio.create_task(bridge.retire_idle_keyboard(s,1,9,delay=0))
        await asyncio.sleep(.01);s._stop_hid.assert_not_awaited()
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):await task

    async def test_real_key_retires_only_after_release_and_cancels_old_timer(self):
        s=FakeServer();s._kb_service_id=9
        original=AsyncMock(return_value=(200,b'ok'))
        await bridge.keyboard_report(s,b'{"usages":[4]}',original)
        self.assertIsNone(getattr(s,'_native_keyboard_idle',None))
        await bridge.keyboard_report(s,b'{"usages":[]}',original)
        task=s._native_keyboard_idle;self.assertIsNotNone(task)
        await bridge.keyboard_report(s,b'{"usages":[5]}',original)
        with self.assertRaises(asyncio.CancelledError):await task
        self.assertIsNone(s._native_keyboard_idle)
        self.assertEqual(original.await_count,3)

    async def test_mount_usbmux_race_is_transient(self):
        with patch.object(bridge,'scan_usb_serials',new=AsyncMock(return_value={'phone'})) as scan:
            self.assertEqual(await bridge.classify_mount_result('phone','Device not found: usbmux has no device matching udid phone'),'detached')
            scan.assert_not_awaited()

    async def test_http_patch(self):
        # Patch a subclass so the original fixture remains available to other tests.
        class Patched(FakeServer):pass
        module=types.ModuleType('fixture');module.__dict__.update(asyncio=asyncio,_respond=_respond);module.ScreenStreamServer=Patched
        bridge.install_patch(module,'test-secret',8766)
        s=Patched()
        server=await asyncio.start_server(s._serve_connection,'127.0.0.1',0)
        port=server.sockets[0].getsockname()[1]
        async def request(token,path='/native-input',body=b'{"op":"button","name":"home"}',origin=False):
            r,w=await asyncio.open_connection('127.0.0.1',port)
            header=f'POST {path} HTTP/1.1\r\nHost: 127.0.0.1:8766\r\nX-Mirror-Token: {token}\r\nConnection: close\r\nContent-Length: {len(body)}\r\n'
            if origin:header+='Origin: null\r\n'
            w.write(header.encode()+b'\r\n'+body);await w.drain();result=await r.read();w.close();await w.wait_closed();return result
        async with server:
            self.assertIn(b'403',await request('wrong'))
            self.assertIn(b'403',await request('test-secret',origin=True))
            self.assertIn(b'403',await request('test-secret','/touch'))
            self.assertIn(b'200 OK',await request('test-secret'))
            self.assertEqual(s.calls,[('button',{'name':'home','state':'press'})])

if __name__=='__main__':unittest.main(verbosity=2)
