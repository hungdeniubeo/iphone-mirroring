"""Regression tests against the real bridge, with deterministic fake device I/O.
No USB device, package install, network service, or credentials are required.
"""
import asyncio
import contextlib
import json
import os
import pathlib
import plistlib
import subprocess
import tempfile
import time
import types
import unittest
from unittest.mock import patch

from test_bridge import FakeServer, bridge, _respond

ROOT = pathlib.Path(__file__).resolve().parents[1]

def job(op, **values):
    return bridge.encode(dict(op=op, **values))

def record(kind, payload=b'x'):
    return (len(payload)+1).to_bytes(4,'big')+bytes([kind])+payload

class Validation(unittest.TestCase):
    def test_unicode_round_trip(self):
        text='Tiếng Việt 😃\n漢字\tمرحبا'
        self.assertEqual(bridge.parse_job(job('paste', text=text))['text'], text)
    def test_request_limit(self):
        data=job('paste',text='a')
        exact=job('paste',text='a'*(48000-len(data)+1))
        self.assertEqual(len(exact),48000)
        bridge.parse_job(exact)
        with self.assertRaises(ValueError): bridge.parse_job(exact+b' ')
    def test_touch_bounds(self):
        for x,y in [(0,0),(65535,65535),(0,65535),(65535,0)]:
            self.assertEqual(bridge.parse_job(job('touch',type='contact',x=x,y=y))['x'],x)
    def test_keyboard_max_report(self):
        self.assertEqual(bridge.parse_job(job('key',usages=list(range(16))))['usages'],list(range(16)))
    def test_patch_rejects_missing_anchor(self):
        with self.assertRaises(RuntimeError): bridge.replace_once('a','b','c')
    def test_patch_rejects_duplicate_anchor(self):
        with self.assertRaises(RuntimeError): bridge.replace_once('aa','a','b')
    def test_patch_replaces_once(self):
        self.assertEqual(bridge.replace_once('abc','b','xyz'),'axyzc')

# Each named method is an independently reported test (not one counted assertion).
INVALID = {
    'empty':b'', 'malformed_json':b'{', 'invalid_utf8':b'\xff', 'array':b'[]', 'null':b'null',
    'scalar':b'42', 'missing_op':b'{}', 'unknown_op':job('bad'),
    'touch_missing_x':job('touch',type='contact',y=0),
    'touch_missing_y':job('touch',type='contact',x=0),
    'touch_negative':job('touch',type='contact',x=-1,y=1),
    'touch_overflow':job('touch',type='contact',x=0,y=65536),
    'touch_boolean':job('touch',type='contact',x=True,y=0),
    'touch_float':job('touch',type='contact',x=1.0,y=0),
    'touch_string':job('touch',type='contact',x='1',y=0),
    'touch_bad_type':job('touch',type='tap',x=1,y=1),
    'key_missing':job('key'), 'key_not_array':job('key',usages='1'),
    'key_too_many':job('key',usages=list(range(17))), 'key_negative':job('key',usages=[-1]),
    'key_overflow':job('key',usages=[256]), 'key_boolean':job('key',usages=[True]),
    'key_float':job('key',usages=[4.0]), 'key_string':job('key',usages=['4']),
    'button_unknown':job('button',name='unknown'), 'button_missing':job('button'),
    'button_unhashable':job('button',name=[]), 'button_state':job('button',name='home',state='hold'),
    'paste_missing_text':job('paste'), 'paste_empty':job('paste',text=''),
    'paste_nonstring':job('paste',text=123), 'clipboard_empty':job('clipboard-set',text=''),
    'clipboard_array':job('clipboard-set',text=['x']), 'oversize':job('paste',text='a'*48000),
}

class Input(unittest.IsolatedAsyncioTestCase):
    async def test_keyboard_release(self):
        s=FakeServer(); self.assertEqual((await bridge.dispatch_job(s,job('key',usages=[])))[0],200)
        self.assertEqual(s.calls,[('key',[])])
    async def test_keyboard_chord(self):
        s=FakeServer(); await bridge.dispatch_job(s,job('key',usages=[227,4])); self.assertEqual(s.calls,[('key',[227,4])])
    async def test_warm_keyboard(self):
        s=FakeServer(); called=[]
        async def warm(): called.append(True)
        s._ensure_keyboard=warm
        self.assertEqual((await bridge.dispatch_job(s,job('warm')))[0],200);self.assertEqual(called,[True])
    async def test_copy_chord(self):
        s=FakeServer(); self.assertEqual((await bridge.dispatch_job(s,job('copy')))[0],200)
        self.assertEqual(s.calls,[('key',[227]),('key',[227,6]),('key',[])])
    async def test_push_only_no_paste(self):
        s=FakeServer(); text='đồng bộ 🧪';self.assertEqual((await bridge.dispatch_job(s,job('clipboard-set',text=text)))[0],200)
        self.assertEqual(s.calls,[('clipboard',text)])
    async def test_push_failure(self):
        s=FakeServer();s.fail=True
        self.assertEqual((await bridge.dispatch_job(s,job('clipboard-set',text='new')))[0],503)
        self.assertEqual(s.calls,[('clipboard','new')])
    async def test_paste_session_switch(self):
        s=FakeServer()
        async def switch(*,text): s._active_session_id=2
        s._clipboard_set=switch
        self.assertEqual((await bridge.dispatch_job(s,job('paste',text='new')))[0],503);self.assertEqual(s.calls,[])
    async def test_push_session_switch(self):
        s=FakeServer()
        async def switch(*,text): s._active_session_id=2
        s._clipboard_set=switch
        self.assertEqual((await bridge.dispatch_job(s,job('clipboard-set',text='new')))[0],503)
    async def test_clipboard_writes_serialize(self):
        s=FakeServer();entered=asyncio.Event();release=asyncio.Event();order=[]
        async def write(*,text):
            order.append('begin:'+text)
            if text=='first':entered.set();await release.wait()
            order.append('end:'+text)
        s._clipboard_set=write
        a=asyncio.create_task(bridge.dispatch_job(s,job('clipboard-set',text='first')))
        await asyncio.wait_for(entered.wait(),1)
        b=asyncio.create_task(bridge.dispatch_job(s,job('paste',text='second')))
        try:
            await asyncio.sleep(0);self.assertEqual(order,['begin:first'])
        finally:release.set()
        self.assertEqual([r[0] for r in await asyncio.gather(a,b)],[200,200])
        self.assertEqual(order,['begin:first','end:first','begin:second','end:second'])
    async def test_touch_failure_attempts_release(self):
        s=FakeServer();orig=s._handle_touch
        async def handler(body):
            if json.loads(body)['type']=='contact':return 500,b'failed'
            return await orig(body)
        s._handle_touch=handler
        self.assertEqual((await bridge.dispatch_job(s,job('touch',type='contact',x=4,y=5)))[0],503)
        self.assertEqual(s.calls,[('touch',{'type':'release','x':4,'y':5}),('key',[])])
    async def test_release_clears_touch(self):
        s=FakeServer()
        for t in ['contact','release']:self.assertEqual((await bridge.dispatch_job(s,job('touch',type=t,x=10,y=20)))[0],200)
        self.assertIsNone(s._native_touch)
        await bridge.dispatch_job(s,job('release-all'));self.assertEqual(s.calls[-1],('key',[]));self.assertEqual(len(s.calls),3)
    async def test_new_session_discards_old_touch(self):
        s=FakeServer();await bridge.dispatch_job(s,job('touch',type='contact',x=4,y=5));s._active_session_id=2
        s.calls.clear();await bridge.dispatch_job(s,job('release-all'))
        self.assertEqual(s.calls,[('key',[])])
    async def test_disconnect_during_chord(self):
        s=FakeServer()
        async def key(body):s._device_disconnected.set();s.calls.append(json.loads(body));return 200,b'ok'
        s._handle_key=key
        self.assertEqual((await bridge.dispatch_job(s,job('copy')))[0],503)
        self.assertEqual(s.calls,[{'usages':[227]}])
    async def test_no_active_service(self):
        s=FakeServer();s._active_service=None
        self.assertEqual((await bridge.dispatch_job(s,job('button',name='home')))[0],503);self.assertEqual(s.calls,[])
    async def test_touch_burst_order(self):
        s=FakeServer();payloads=[job('touch',type='contact',x=i,y=i) for i in range(100)]+[job('touch',type='release',x=99,y=99)]
        results=await asyncio.gather(*(bridge.dispatch_job(s,p) for p in payloads))
        self.assertTrue(all(r[0]==200 for r in results));self.assertEqual([x[1]['x'] for x in s.calls],list(range(100))+[99]);self.assertIsNone(s._native_touch)

# Invalid requests must never invoke actual device operations, not merely parse.
def invalid_case(payload):
    async def test(self):
        s=FakeServer();self.assertEqual((await bridge.dispatch_job(s,payload))[0],400);self.assertEqual(s.calls,[])
    return test
for name,payload in INVALID.items():setattr(Input,'test_reject_'+name,invalid_case(payload))

def button_case(name,state):
    async def test(self):
        s=FakeServer();self.assertEqual((await bridge.dispatch_job(s,job('button',name=name,state=state)))[0],200)
        self.assertEqual(s.calls,[('button',{'name':name,'state':state})])
    return test
for name in sorted(bridge.BUTTONS):
    for state in ['press','down','up']:setattr(Input,'test_button_'+name.replace('-','_')+'_'+state,button_case(name,state))

class Media(unittest.IsolatedAsyncioTestCase):
    async def test_fifo_key_delta(self):
        q=bridge.NativeMediaQueue();expected=[record(0,b'key')]+[record(1,bytes([i])) for i in range(10)]
        for m in expected:q.put_nowait(m)
        self.assertEqual([await q.get() for _ in expected],expected);self.assertTrue(q.empty())
    async def test_queue_limit_boundary(self):
        q=bridge.NativeMediaQueue()
        for i in range(15):q.put_nowait(record(1));self.assertFalse(q.full())
        q.put_nowait(record(1));self.assertTrue(q.full());self.assertEqual(q.qsize(),16)
    async def test_age_boundary(self):
        q=bridge.NativeMediaQueue()
        with patch.object(bridge.time,'monotonic',return_value=10):q.put_nowait(record(1))
        with patch.object(bridge.time,'monotonic',return_value=10.20):self.assertFalse(q.full())
        with patch.object(bridge.time,'monotonic',return_value=10.23):self.assertTrue(q.full())
    async def test_empty_raises(self):
        with self.assertRaises(asyncio.QueueEmpty):bridge.NativeMediaQueue().get_nowait()
    async def test_control_types_survive_drop(self):
        q=bridge.NativeMediaQueue();control=[record(k) for k in (3,4,5)]
        for m in control+[record(1) for _ in range(16)]:q.put_nowait(m)
        while not q.empty():q.get_nowait()
        q.put_nowait(record(0))
        self.assertEqual([await q.get() for _ in range(4)],control+[record(0)])
    async def test_control_latest_only(self):
        q=bridge.NativeMediaQueue();q.put_nowait(record(4,b'old'));q.get_nowait();q.put_nowait(record(4,b'new'));q.get_nowait();q.put_nowait(record(0))
        self.assertEqual(await q.get(),record(4,b'new'));self.assertEqual(await q.get(),record(0))
    async def test_repeated_overflow_recovery(self):
        q=bridge.NativeMediaQueue()
        for i in range(100):
            q.put_nowait(record(3,bytes([i])))
            for _ in range(16):q.put_nowait(record(1))
            while not q.empty():q.get_nowait()
            q.put_nowait(record(0,bytes([i])))
            self.assertEqual(await q.get(),record(3,bytes([i])));self.assertEqual(await q.get(),record(0,bytes([i])))
    async def test_cancel_wait_does_not_consume_future_frame(self):
        q=bridge.NativeMediaQueue();task=asyncio.create_task(q.get());await asyncio.sleep(0);task.cancel()
        with self.assertRaises(asyncio.CancelledError):await task
        q.put_nowait(record(0));self.assertEqual(await q.get(),record(0))
    async def test_media_next_frame(self):
        q=bridge.NativeMediaQueue();q.put_nowait(record(0));r=types.SimpleNamespace(at_eof=lambda:False);w=types.SimpleNamespace(is_closing=lambda:False)
        self.assertEqual(await bridge.media_next(q,r,w),record(0))
    async def test_media_next_eof(self):
        r=types.SimpleNamespace(at_eof=lambda:True);w=types.SimpleNamespace(is_closing=lambda:False)
        self.assertIsNone(await bridge.media_next(bridge.NativeMediaQueue(),r,w))
    async def test_media_next_closed(self):
        r=types.SimpleNamespace(at_eof=lambda:False);w=types.SimpleNamespace(is_closing=lambda:True)
        self.assertIsNone(await bridge.media_next(bridge.NativeMediaQueue(),r,w))
    async def test_idle_heartbeat(self):
        # Mock only elapsed time and the wait primitive, not the media_next policy.
        q=bridge.NativeMediaQueue();r=types.SimpleNamespace(at_eof=lambda:False);w=types.SimpleNamespace(is_closing=lambda:False)
        async def timeout(coro,seconds):coro.close();raise TimeoutError
        with patch.object(bridge.time,'monotonic',side_effect=[1,6.1]),patch.object(bridge.asyncio,'wait_for',timeout):
            self.assertEqual(await bridge.media_next(q,r,w),record(6,b''))

class HTTP(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        class Patched(FakeServer):pass
        mod=types.ModuleType('fixture');mod.__dict__.update(asyncio=asyncio,_respond=_respond);mod.ScreenStreamServer=Patched
        bridge.install_patch(mod,'test-secret',8766)
        self.device=Patched();self.listener=await asyncio.start_server(self.device._serve_connection,'127.0.0.1',0)
        self.port=self.listener.sockets[0].getsockname()[1]
    async def asyncTearDown(self):
        self.listener.close();await self.listener.wait_closed()
    async def request(self,body=None,token='test-secret',host='127.0.0.1:8766',path='/native-input',origin=None):
        body=body if body is not None else job('button',name='home')
        reader,writer=await asyncio.open_connection('127.0.0.1',self.port)
        header=f'POST {path} HTTP/1.1\r\nHost: {host}\r\nX-Mirror-Token: {token}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n'
        if origin is not None:header+='Origin: '+origin+'\r\n'
        try:
            writer.write(header.encode()+b'\r\n'+body);await writer.drain();return await asyncio.wait_for(reader.read(),2)
        finally:writer.close();await writer.wait_closed()
    async def test_bad_token(self):self.assertIn(b'403',await self.request(token='bad'));self.assertEqual(self.device.calls,[])
    async def test_blank_token(self):self.assertIn(b'403',await self.request(token=''));self.assertEqual(self.device.calls,[])
    async def test_external_host(self):self.assertIn(b'403',await self.request(host='example.com'));self.assertEqual(self.device.calls,[])
    async def test_wrong_port(self):self.assertIn(b'403',await self.request(host='127.0.0.1:1234'));self.assertEqual(self.device.calls,[])
    async def test_origin_rejected_even_same_origin(self):self.assertIn(b'403',await self.request(origin='http://127.0.0.1:8766'));self.assertEqual(self.device.calls,[])
    async def test_null_origin_rejected(self):self.assertIn(b'403',await self.request(origin='null'));self.assertEqual(self.device.calls,[])
    async def test_old_key_route(self):self.assertIn(b'403',await self.request(path='/key'))
    async def test_old_button_route(self):self.assertIn(b'403',await self.request(path='/button'))
    async def test_old_touch_route(self):self.assertIn(b'403',await self.request(path='/touch'))
    async def test_bad_json(self):self.assertIn(b'400 Bad Request',await self.request(body=b'{'));self.assertEqual(self.device.calls,[])
    async def test_offline_status(self):self.device._device_disconnected.set();self.assertIn(b'503 Device Not Ready',await self.request());self.assertEqual(self.device.calls,[])
    async def test_authenticated_input(self):self.assertIn(b'200 OK',await self.request());self.assertEqual(self.device.calls,[('button',{'name':'home','state':'press'})])

class Packaging(unittest.TestCase):
    def test_bundle_identity(self):
        p=plistlib.loads((ROOT/'Info.plist').read_bytes());self.assertEqual(p['CFBundleIdentifier'],'local.iphonemirror.unified');self.assertEqual(p['CFBundleExecutable'],'iPhoneMirrorUnified')
    def test_bundle_version(self):
        p=plistlib.loads((ROOT/'Info.plist').read_bytes());self.assertRegex(p['CFBundleShortVersionString'],r'^\d+\.\d+\.\d+$');self.assertTrue(p['CFBundleVersion'].isdigit())
    def test_no_insecure_transport_override(self):
        p=plistlib.loads((ROOT/'Info.plist').read_bytes());self.assertFalse(p.get('NSAppTransportSecurity',{}).get('NSAllowsArbitraryLoads',False))
    def test_build_requires_macos(self):
        if os.uname().sysname=='Darwin':self.skipTest('macOS is the supported build host')
        r=subprocess.run(['bash',str(ROOT/'build.sh'),'--build-only'],capture_output=True,text=True,timeout=5)
        self.assertNotEqual(r.returncode,0);self.assertIn('Build requires macOS',r.stderr)
    def test_installer_rejects_wrong_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            app=pathlib.Path(tmp)/'Mirror.app';app.mkdir();marker=app/'keep';marker.write_text('original')
            r=subprocess.run(['bash',str(ROOT/'scripts/install-update.sh'),'999999',str(app),str(pathlib.Path(tmp)/'wrong.app'),tmp],capture_output=True,timeout=5)
            self.assertNotEqual(r.returncode,0);self.assertEqual(marker.read_text(),'original')
    def test_installer_rejects_pid_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            app=pathlib.Path(tmp)/'Mirror.app';app.mkdir();stage=pathlib.Path(tmp)/'.iPhoneMirror-update-test'
            r=subprocess.run(['bash',str(ROOT/'scripts/install-update.sh'),'0',str(app),str(stage/'extracted/iPhoneMirror Unified.app'),str(stage)],capture_output=True,timeout=5)
            self.assertNotEqual(r.returncode,0);self.assertTrue(app.is_dir())
