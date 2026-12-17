# /// script
# requires-python = ">=3.13,<3.14"
# dependencies = ["pymobiledevice3==11.64.0"]
# ///
"""Local USB/HEVC bridge for the native macOS viewer.
Runtime extension of pymobiledevice3 v11.64.0 (GPL-3.0); no package files changed.
No VNC, decode, framebuffer conversion or browser in this process.
"""
from __future__ import annotations
import argparse
import asyncio
import contextlib
from collections import deque
import hmac
import importlib.metadata
import inspect
import json
import logging
import os
import signal
import sys
import textwrap
import time
import uuid
from pathlib import Path

VERSION = '11.64.0'
BUTTONS = {'home', 'lock', 'volume-up', 'volume-down', 'mute', 'siri'}
LOG = logging.getLogger('native-bridge')
SETUP_BLOCKED = 42
WARM_FALLBACK = 43
USB_SCAN_INTERVAL = .15
USB_DISCOVERY_INTERVAL = .10
RECOVERY_REQUEST_INTERVAL = .05
WARM_OPEN_RETRY_LIMIT = 2



def replace_once(src, old, new):
    if src.count(old) != 1:
        raise RuntimeError('Pinned upstream HTTP anchor changed: ' + old[:65])
    return src.replace(old, new, 1)


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':')).encode('utf-8')


SYSTEM_PANELS = {
    'notifications': (0.16, 0.0, 0.74),
    'app-switcher': (0.50, 0.995, 0.48),
    'control-center': (0.94, 0.0, 0.60),
    'control-center-home-button': (0.50, 1.0, 0.40),
}


def panel_points(name, rotation):
    """Edge gesture in displayed coordinates, mapped to the native touch surface."""
    if name not in SYSTEM_PANELS or type(rotation) is not int or rotation not in (0,90,180,270):
        raise ValueError('invalid system panel or orientation')
    x, start, end = SYSTEM_PANELS[name]
    points = []
    for step in range(13):
        y = start + (end-start)*step/12
        a,b = {0:(x,y),90:(y,1-x),180:(1-x,1-y),270:(1-y,x)}[rotation]
        points.append((round(a*65535),round(b*65535)))
    return points


async def open_settings_app(server):
    # Fixed system app only, through the same already paired RSD session.
    from pymobiledevice3.remote.core_device.app_service import AppServiceService
    async with AppServiceService(server._rsd) as service:
        await service.launch_application('com.apple.Preferences', kill_existing=False)


async def restart_connected_iphone(server, alive):
    # Use only the serial of the active USB device; never choose the first
    # phone or prompt to pair another device. Do not retry a reboot request.
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.diagnostics import DiagnosticsService
    serial = getattr(server._rsd, 'udid', None)
    if not isinstance(serial, str) or not serial or not alive():
        raise ConnectionError('no active iPhone')
    async with await create_using_usbmux(serial=serial, connection_type='USB', autopair=False) as lockdown:
        async with DiagnosticsService(lockdown) as service:
            if not alive():
                raise ConnectionError('session changed before restart')
            await service.restart()
    # The device restarts when the diagnostics connection closes.


def parse_job(body):
    if len(body) > 48000:
        raise ValueError('request too large')
    data = json.loads(body)
    if not isinstance(data, dict):
        raise ValueError('invalid request')
    op = data.get('op')
    if op == 'touch':
        if data.get('type') not in ('contact', 'release') or any(type(data.get(k)) is not int or not 0 <= data[k] <= 65535 for k in ('x','y')):
            raise ValueError('invalid touch')
    elif op == 'key':
        u = data.get('usages')
        if not isinstance(u, list) or len(u) > 16 or any(type(v) is not int or not 0 <= v <= 255 for v in u):
            raise ValueError('invalid keyboard report')
    elif op == 'button':
        if data.get('name') not in BUTTONS or data.get('state','press') not in ('press','down','up'):
            raise ValueError('invalid button')
    elif op == 'system-panel':
        panel_points(data.get('name'), data.get('rotation'))
        panel_points(data.get('name'), data.get('touchRotation',data.get('rotation')))
    elif op in ('open-settings', 'app-switcher-home'):
        if set(data) != {'op'}:
            raise ValueError('invalid system request')
    elif op == 'restart-device':
        if set(data) != {'op','confirm'} or data.get('confirm') is not True:
            raise ValueError('restart requires explicit confirmation')
    elif op in ('paste','clipboard-set'):
        if not isinstance(data.get('text'), str) or not data['text']:
            raise ValueError('no text')
    elif op == 'copy':
        if set(data)-{'op','capture'} or type(data.get('capture',False)) is not bool:
            raise ValueError('invalid copy request')
    elif op not in ('warm','release-all'):
        raise ValueError('unknown command')
    return data


async def read_clipboard_snapshot(server):
    # Primary representations only: rich Notes formats can stall the daemon.
    from pymobiledevice3.remote.core_device.pasteboard_service import read_pasteboard, _change_id
    snapshot,content = await read_pasteboard(server._rsd)
    return _change_id(snapshot),content.text


async def capture_phone_copy(server, chord, alive):
    """Return only text from a new device clipboard change, not stale content."""
    before = None
    try:
        before,_ = await asyncio.wait_for(read_clipboard_snapshot(server),.6)
    except Exception:
        pass
    await chord(6)
    if before is None:
        return 200,encode({'text':None})
    deadline=time.monotonic()+1.0
    while alive() and time.monotonic()<deadline:
        try:
            after,text=await asyncio.wait_for(read_clipboard_snapshot(server),min(.35,max(.01,deadline-time.monotonic())))
            if after is not None and after!=before:
                return 200,encode({'text':text if isinstance(text,str) and len(text.encode('utf-8'))<=40000 else None})
        except Exception:
            pass
        await asyncio.sleep(.04)
    return 200,encode({'text':None})


async def confirmed_clipboard_text(server,text):
    """Wait for the real device SET_REPLY before acknowledging or pasting."""
    from pymobiledevice3.remote.core_device import pasteboard_service as pb
    monitor=server._clipboard_monitor
    fingerprint=pb._fingerprint(text.encode('utf-8'))
    if monitor is not None:
        monitor._recent_host_content[fingerprint]=time.monotonic()
    async with pb.PasteboardService(server._rsd) as service:
        reply=await service.set_text(text)
    if reply.get('command')!=pb.SET_REPLY_COMMAND:
        raise RuntimeError('Device clipboard write not confirmed')
    if monitor is not None:
        change=pb._change_id(reply)
        if change is not None:
            monitor._own_changes=[*monitor._own_changes,change][-16:]
        monitor._recent_host_content[fingerprint]=time.monotonic()


async def dispatch_job(server, body):
    """One acknowledged input path; no fire-and-forget ACK before HID dispatch.
    The lock is independent of the media writer and clipboard event polling.
    """
    try:
        data = parse_job(body)
    except (ValueError, TypeError, UnicodeError):
        return 400, b'invalid request'
    t = time.monotonic()
    # Background clipboard pushes must not hold the touch/keyboard lock.
    # The dedicated clipboard lock also fences explicit paste against them.
    if data['op'] == 'clipboard-set':
        session = getattr(server, '_active_session_id', None)
        try:
            async with server._native_clip_lock:
                if (server._device_disconnected.is_set() or server._active_service is None
                        or getattr(server, '_active_session_id', None) != session):
                    return 503, b'device not ready'
                await asyncio.wait_for(server._clipboard_set(text=data['text']), timeout=8)
                if server._device_disconnected.is_set() or getattr(server, '_active_session_id', None) != session:
                    return 503, b'session changed'
            return 200, b'ok'
        except Exception as exc:
            LOG.warning('Clipboard write failed (%s)', type(exc).__name__)
            return 503, b'clipboard write failed'
    # Capture the session before waiting for the lock: a delayed job from
    # the old session must never execute against a newly recovered phone.
    session = getattr(server, '_active_session_id', None)
    async with server._native_lock:
        if (session is None or server._device_disconnected.is_set() or server._active_service is None
                or getattr(server, '_active_session_id', None) != session):
            return 503, b'device session changed'
        if getattr(server, '_native_session', None) != session:
            server._native_session = session
            server._native_touch = None
        def alive():
            return (not server._device_disconnected.is_set() and server._active_service is not None
                    and getattr(server, '_active_session_id', None) == session)
        async def checked(handler, payload):
            if not alive():
                raise ConnectionError('session changed')
            code, _ = await handler(encode(payload))
            if not alive():
                raise ConnectionError('session changed during input')
            if code != 200:
                raise RuntimeError('device rejected input')
        async def key(usages):
            await checked(server._handle_key, {'usages': usages})
        async def chord(usage):
            try:
                await key([227])
                await key([227,usage])
                await asyncio.sleep(.025)
            finally:
                if alive():
                    with contextlib.suppress(Exception):
                        await key([])
        async def release_touch():
            if server._native_touch is not None:
                x,y = server._native_touch
                await checked(server._handle_touch, {'type':'release','x':x,'y':y})
                server._native_touch = None
        async def run():
            op = data['op']
            if op == 'warm':
                await server._ensure_keyboard()
            elif op == 'touch':
                point = (data['x'],data['y'])
                # Keep an uncertain contact tracked until an acknowledged release.
                if data['type'] == 'contact':
                    server._native_touch = point
                await checked(server._handle_touch, {k:data[k] for k in ('type','x','y')})
                if data['type'] == 'release':
                    server._native_touch = None
            elif op == 'key':
                await key(data['usages'])
            elif op == 'button':
                await checked(server._handle_button, {'name':data['name'],'state':data.get('state','press')})
            elif op == 'system-panel':
                rotation=data['rotation']
                if getattr(server, '_display_rotation', None)!=rotation:
                    return 422, b'orientation changed'
                await release_touch()
                await key([])
                try:
                    name=data['name']
                    # A pre-rotated frame has a different visible touch
                    # transform from the wire orientation. Keep the latter
                    # as the stale-input fence, not as the gesture transform.
                    touch_rotation=data.get('touchRotation',rotation)
                    for x,y in panel_points(name,touch_rotation):
                        if getattr(server, '_display_rotation', None)!=rotation:
                            raise RuntimeError('orientation changed')
                        server._native_touch=(x,y)
                        await checked(server._handle_touch, {'type':'contact','x':x,'y':y})
                        await asyncio.sleep(.032 if name=='app-switcher' else (.025 if name=='notifications' else .018))
                    if name=='app-switcher':
                        # Repeat in-contact samples at the end of the swipe.
                        # A silent pause may not register as a held digitizer
                        # contact on all remote HID implementations.
                        for _ in range(8):
                            if getattr(server,'_display_rotation',None)!=rotation:
                                raise RuntimeError('orientation changed')
                            await checked(server._handle_touch, {'type':'contact','x':x,'y':y})
                            await asyncio.sleep(.075)
                    if getattr(server,'_display_rotation',None)!=rotation:
                        raise RuntimeError('orientation changed')
                finally:
                    if alive():
                        await release_touch()
            elif op == 'app-switcher-home':
                await release_touch()
                await key([])
                # Explicit alternate for devices with a Home button.
                try:
                    for index in range(2):
                        await checked(server._handle_button, {'name':'home','state':'press'})
                        if index == 0:
                            await asyncio.sleep(.12)
                except (Exception, asyncio.CancelledError):
                    if alive():
                        with contextlib.suppress(Exception):
                            await checked(server._handle_button, {'name':'home','state':'up'})
                    raise
            elif op == 'restart-device':
                await release_touch()
                await key([])
                try:
                    await asyncio.wait_for(restart_connected_iphone(server, alive), timeout=8)
                except Exception as exc:
                    LOG.info('iPhone restart not confirmed (%s)',type(exc).__name__)
                    if alive():
                        return 422, b'restart not confirmed; check iPhone before retrying'
                    raise
                return 200, b'restart acknowledged'
            elif op == 'open-settings':
                await release_touch()
                await key([])
                try:
                    await asyncio.wait_for(open_settings_app(server), timeout=8)
                except Exception as exc:
                    LOG.info('Settings launch unavailable (%s)',type(exc).__name__)
                    if alive():
                        return 422, b'Settings launch unavailable'
                    raise
                if not alive():
                    raise ConnectionError('session changed')
            elif op == 'release-all':
                await release_touch()
                await key([])
            elif op == 'copy':
                if data.get('capture'):
                    async with server._native_clip_lock:
                        return await capture_phone_copy(server,chord,alive)
                await chord(6)
            elif op == 'paste':
                # Use the service's actual UTF-8 pasteboard setter. Do NOT send
                # Cmd+V on failure; doing so could paste an older clipboard.
                async with server._native_clip_lock:
                    await asyncio.wait_for(server._clipboard_set(text=data['text']), timeout=8)
                    if not alive():
                        raise ConnectionError('session changed during clipboard write')
                    await chord(25)
                    await asyncio.sleep(.05)
        try:
            result = await asyncio.wait_for(run(), timeout=12)
            if data['op']=='restart-device' and result==(200,b'restart acknowledged'):
                return result
            if not alive():
                return 503, b'device session changed'
            return result if result is not None else (200, b'ok')
        except (Exception, asyncio.CancelledError) as exc:
            # No clipboard/key content in log. Never retry an ambiguous input.
            LOG.warning('Input %s failed (%s)', data['op'], type(exc).__name__)
            if alive() and data['op'] in ('touch', 'key', 'release-all', 'system-panel', 'open-settings', 'app-switcher-home', 'restart-device'):
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(release_touch(), timeout=.5)
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(key([]), timeout=.5)
            if isinstance(exc, asyncio.CancelledError):
                raise
            return 503, b'input failed; check device'
        finally:
            server._native_hid_ms = (time.monotonic()-t)*1000


class NativeMediaQueue:
    """Soft bound in frames AND age; preserve upstream recovery semantics.

    ScreenStreamServer drains via get_nowait() before marking needs_key. Carry
    control records (format, rotation, online state) across that drain; the
    native consumer uses get(), never drops independent HEVC delta frames.
    """
    def __init__(self):
        self.items = deque()
        self.controls = {}
        self.ready = asyncio.Event()

    def qsize(self):
        return len(self.items)

    def empty(self):
        return not self.items

    def full(self):
        return len(self.items) >= 16 or bool(self.items and time.monotonic()-self.items[0][0] > .22)

    def put_nowait(self, msg):
        if len(msg) > 4 and msg[4] in (3, 4, 5):
            self.controls.pop(msg[4], None)
        self.items.append((time.monotonic(), msg))
        self.ready.set()

    def get_nowait(self):
        if not self.items:
            raise asyncio.QueueEmpty
        _, msg = self.items.popleft()
        if len(msg) > 4 and msg[4] in (3, 4, 5):
            self.controls[msg[4]] = msg
        if not self.items and not self.controls:
            self.ready.clear()
        return msg

    def take_ready(self):
        # Consumer read, not the upstream overflow-drain get_nowait().
        # Retained control records must precede the next video access unit.
        if self.controls:
            kind = min(self.controls)
            return self.controls.pop(kind)
        if not self.items:
            raise asyncio.QueueEmpty
        _, msg = self.items.popleft()
        return msg

    async def get(self):
        while not self.items and not self.controls:
            self.ready.clear()
            await self.ready.wait()
        return self.take_ready()


def write_media_chunk(writer, msg):
    # Python 3.13's selector transport supports vectored writes (sendmsg on
    # macOS). Avoid assembling another complete copy of each compressed AU.
    # Other transports may concatenate internally; wire bytes are identical.
    writer.writelines((f"{len(msg):x}\r\n".encode("ascii"), msg, b"\r\n"))


async def media_next(queue, reader, writer):
    # A static screen is not a dead connection. An idle heartbeat keeps the
    # viewer's HTTP request alive; the upstream RTCP watchdog judges device health.
    deadline = time.monotonic() + 5.0
    while not reader.at_eof() and not writer.is_closing():
        try:
            return queue.take_ready()
        except asyncio.QueueEmpty:
            pass
        try:
            return await asyncio.wait_for(queue.get(), 1.0)
        except TimeoutError:
            if time.monotonic() >= deadline:
                return b"\x00\x00\x00\x01\x06"
    return None



async def audio_next(queue, reader, writer):
    deadline=time.monotonic()+5
    while not reader.at_eof() and not writer.is_closing():
        try:
            return queue.get_nowait()
        except asyncio.QueueEmpty:
            pass
        try:
            return await asyncio.wait_for(queue.get(),1)
        except TimeoutError:
            if time.monotonic()>=deadline:
                return bytes(4)
    return None


# Capture on demand through the same paired RSD session, not the Mac preview.
# No screenshot pixels are logged, cached in the bridge, or sent off-machine.
MAX_SCREENSHOT = 32 * 1024 * 1024


def valid_screenshot(data):
    if not isinstance(data, bytes) or not 33 <= len(data) <= MAX_SCREENSHOT:
        return False
    if data[:16] != b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR':
        return False
    w, h = (int.from_bytes(data[i:i+4], 'big') for i in (16, 20))
    return 0 < w <= 16384 and 0 < h <= 16384 and w*h <= 64_000_000


async def capture_device_png(rsd):
    from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
    from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot
    async with DvtProvider(rsd) as provider, Screenshot(provider) as screenshot:
        return await screenshot.get_screenshot()


async def capture_screenshot(server, timeout=15):
    def live():
        return server._active_service is not None and not server._device_disconnected.is_set()
    if not live():
        return 503, b'device not ready'
    if server._native_capture_lock.locked():
        return 409, b'capture already running'
    session = server._active_session_id
    async with server._native_capture_lock:
        try:
            data = await asyncio.wait_for(capture_device_png(server._rsd), timeout=timeout)
            if not live() or server._active_session_id != session:
                return 503, b'device session changed'
            if not valid_screenshot(data):
                return 503, b'invalid screenshot'
            return 200, data
        except Exception as exc:
            LOG.warning('Screenshot failed (%s)', type(exc).__name__)
            return 503, b'screenshot unavailable on this device'


def process_metrics(rows):
    import math
    result=[]
    for row in rows:
        if not isinstance(row,dict):continue
        pid=row.get('pid');name=row.get('name')
        if type(pid) is not int or pid<0 or not isinstance(name,str):continue
        cpu=row.get('cpuUsage');memory=row.get('physFootprint')
        cpu=float(cpu) if type(cpu) in (int,float) and 0<=cpu<=100000 and math.isfinite(cpu) else None
        memory=memory if type(memory) is int and 0<=memory<2**63 else None
        if cpu is None and memory is None:continue
        name=''.join(c if c.isprintable() else ' ' for c in name[:120])
        result.append(dict(pid=pid,name=name,cpu=cpu,memory=memory))
    return sorted(result,key=lambda x:(-(x['cpu'] or 0),-(x['memory'] or 0),x['pid']))[:100]


async def read_process_metrics(rsd):
    from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
    from pymobiledevice3.services.dvt.instruments.sysmontap import Sysmontap
    async with DvtProvider(rsd) as provider:
        tap=await Sysmontap.create(provider,interval=1000)
        async with tap:
            sample=[]
            async for rows in tap.iter_processes():
                sample=process_metrics(rows)
                if sample:return sample
    return []


async def capture_performance(server,timeout=15):
    if server._active_service is None or server._device_disconnected.is_set():
        return 503,b'device not ready'
    if server._native_performance_lock.locked():
        return 409,b'performance sample already running'
    session=server._active_session_id;rsd=server._rsd
    async with server._native_performance_lock:
        try:
            rows=await asyncio.wait_for(read_process_metrics(rsd),timeout)
            if not rows or not rsd.udid or server._device_disconnected.is_set() or server._active_session_id!=session:
                return 503,b'no current telemetry'
            return 200,encode(dict(deviceID=rsd.udid,processes=rows))
        except Exception as exc:
            LOG.warning('Performance sample unavailable (%s)',type(exc).__name__)
            return 503,b'performance telemetry unavailable'


async def scan_usb_serials():
    from pymobiledevice3.usbmux import list_devices
    devices = await asyncio.wait_for(list_devices(), 3)
    return {d.serial for d in devices if d.is_usb}


def normalize_usb_serial(serial):
    return serial.replace('-', '').casefold()


class USBPresence:
    """Two consecutive successful enumerations; errors are not detach evidence."""
    def __init__(self, serial):
        self.serial = normalize_usb_serial(serial)
        self.misses = 0

    def absent(self, serials):
        if serials is None or self.serial in {normalize_usb_serial(s) for s in serials}:
            self.misses = 0
        else:
            self.misses = min(2, self.misses + 1)
        return self.misses >= 2


async def listen_usb_detach(serial, on_detach, create=None):
    """Watch usbmux notifications; never interpret a failed listener as detach."""
    if create is None:
        from pymobiledevice3.usbmux import create_mux
        create = create_mux
    target = normalize_usb_serial(serial)
    mux = await asyncio.wait_for(create(), 2)
    try:
        await asyncio.wait_for(mux.listen(), 2)
        seen = False
        while True:
            await mux.receive_device_state_update()
            present = any(d.is_usb and normalize_usb_serial(d.serial) == target
                          for d in mux.devices)
            if seen and not present:
                on_detach()
                return
            seen = seen or present
    finally:
        await mux.close()


async def watch_usb_events(server, serial, status_file):
    while not server._device_disconnected.is_set():
        try:
            await listen_usb_detach(serial, lambda: mark_tunnel_lost(server, status_file, phase="usb-absent"))
        except Exception as exc:
            LOG.debug('USB event listener unavailable (%s); polling remains active', type(exc).__name__)
        if not server._device_disconnected.is_set():
            await asyncio.sleep(.5)


async def watch_usb_presence(server, serial, status_file, scan=None, interval=USB_SCAN_INTERVAL):
    # Host-only USB enumeration, not a device RPC or a video/FPS test.
    event_task = (asyncio.create_task(watch_usb_events(server, serial, status_file))
                  if scan is None and serial else None)
    scan = scan or scan_usb_serials
    presence = USBPresence(serial) if serial else None
    try:
        await poll_usb_presence(server, presence, status_file, scan, interval)
    finally:
        if event_task:
            event_task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await event_task


async def poll_usb_presence(server, presence, status_file, scan, interval):
    while not server._device_disconnected.is_set():
        if presence is not None:
            try:
                serials = await scan()
            except Exception:
                serials = None
            if presence.absent(serials):
                LOG.warning('USB device absent in two successful scans; ending stale session')
                mark_tunnel_lost(server, status_file, phase="usb-absent")
                break
        try:
            await asyncio.wait_for(server._device_disconnected.wait(), timeout=interval)
        except TimeoutError:
            pass
    # Upstream may set the event without going through our loss handler.
    setup_status(status_file, 'usb-lost', getattr(server,'_native_loss_reason','USB session interrupted')+'. Reconnecting automatically...',
                 session=getattr(server, '_native_epoch', None), phase=getattr(server,'_native_loss_phase','interrupted'))
    LOG.info('USB session lost; automatic recovery requested')


# A fresh virtual physical keyboard hides iOS's software keyboard. Empty
# release-all reports at connection time must never register one. After real
# Mac typing, retire the idle HID session using the upstream cleanup method.
async def retire_idle_keyboard(server, session, service_id, delay=2.0):
    try:
        await asyncio.sleep(delay)
        while True:
            async with server._native_lock:
                if (server._device_disconnected.is_set() or server._active_service is None
                        or server._active_session_id != session or server._kb_service_id != service_id):
                    return
                if server._native_touch is None:
                    await asyncio.wait_for(server._stop_hid(), timeout=3)
                    return
            await asyncio.sleep(.5)
    except asyncio.CancelledError:
        raise
    except Exception as exc:
        LOG.info('Idle keyboard cleanup unavailable (%s)', type(exc).__name__)
    finally:
        if getattr(server, '_native_keyboard_idle', None) is asyncio.current_task():
            server._native_keyboard_idle = None


async def keyboard_report(server, body, original):
    usages = json.loads(body).get('usages', [])
    task = getattr(server, '_native_keyboard_idle', None)
    if task is not None:
        task.cancel()
        server._native_keyboard_idle = None
    if not usages and server._kb_service_id is None:
        return 200, b'ok'
    result = await original(server, body)
    if result[0] == 200 and not usages and server._kb_service_id is not None:
        server._native_keyboard_idle = asyncio.create_task(retire_idle_keyboard(
            server, server._active_session_id, server._kb_service_id))
    return result


async def wait_tcp_tunnel_closed(client, original):
    """The pinned TCP tunnel has independent ingress and egress workers.
    Either worker ending means the duplex transport is unusable. Observe
    their completion without cancelling the other worker; the upstream
    lifecycle lock/exit stack alone owns actual tunnel teardown.
    """
    current = asyncio.current_task()
    workers = {t for t in (getattr(client, '_tun_read_task', None),
                           getattr(client, '_sock_read_task', None)) if t is not None}
    if current in workers:
        return
    if not workers:
        return await original(client)
    done, _ = await asyncio.wait(workers, return_when=asyncio.FIRST_COMPLETED)
    for worker in done:
        if not worker.cancelled():
            worker.result()


def install_tcp_tunnel_monitor(cls):
    original = cls.wait_closed
    async def wait_closed(self):
        return await wait_tcp_tunnel_closed(self, original)
    cls.wait_closed = wait_closed


class TunnelLossHandler(logging.Handler):
    # Exact pinned upstream transport signals only. tun-read terminates on
    # connection reset/OSError even if the reverse sock-read is still parked.
    # Ordinary video stalls and unrelated service errors are not tunnel loss.
    def __init__(self, loop, callback):
        super().__init__(logging.WARNING)
        self.loop = loop
        self.callback = callback

    def emit(self, record):
        message = record.getMessage()
        closed = (record.name == 'pymobiledevice3.remote.userspace_tunnel'
                  and message.startswith('userspace tunnel transport closed (device disconnected?)'))
        reset = (record.name == 'pymobiledevice3.remote.tunnel_service.RemotePairingTcpTunnel'
                 and message.startswith(('got connection reset in tun-read-', 'got oserror in tun-read-')))
        if (closed or reset) and not self.loop.is_closed():
            self.loop.call_soon_threadsafe(self.callback)


def mark_tunnel_lost(server, status_file, reason="USB session interrupted", phase="interrupted"):
    if server._device_disconnected.is_set():
        return
    server._device_disconnected.set()
    server._native_loss_reason=reason
    server._native_loss_phase=phase
    setup_status(status_file, 'usb-lost', reason+'. Reconnecting automatically...',
                 session=getattr(server, '_native_epoch', None), phase=phase)
    with contextlib.suppress(Exception):
        server._broadcast_device_silent(True)


async def watch_native_recovery(server, status_file, interval=RECOVERY_REQUEST_INTERVAL):
    """The private native parent can retire a stuck session even when USB
    enumeration is unchanged. Match the exact epoch; never replay old requests.
    This watcher is independent of USBMux calls and media/HTTP locks.
    """
    epoch = getattr(server, '_native_epoch', None)
    if not status_file or not epoch:
        return
    request = Path(status_file).with_name('recover')
    while not server._device_disconnected.is_set():
        try:
            requested = request.read_text(encoding='utf-8') == epoch
        except (OSError, UnicodeError):
            requested = False
        if requested:
            # A logical media failure is not proof of physical USB loss.
            # Release the old device media observation during orderly cleanup.
            server._native_recovery_requested = True
            LOG.info('Native viewer requested fresh media/tunnel session')
            mark_tunnel_lost(server, status_file,'Media session recovery requested',phase='media-recovery')
            return
        try:
            await asyncio.wait_for(server._device_disconnected.wait(), timeout=interval)
        except TimeoutError:
            pass


def publish_http_listener(server, listener, status_file):
    sockets = listener.sockets or []
    if len(sockets) != 1 or sockets[0].getsockname()[0] != '127.0.0.1':
        listener.close()
        raise RuntimeError('Expected one private IPv4 loopback listener')
    server._http_port = sockets[0].getsockname()[1]
    if server._device_disconnected.is_set():
        return
    setup_status(status_file, 'stream', 'USB bridge ready. Connecting video...', port=server._http_port,
                 session=getattr(server, '_native_epoch', None))
    LOG.info('Private HTTP listener ready on port %d', server._http_port)


class QuietQualityRecovery:
    """One refresh after real motion settles, never a periodic IDR storm."""
    def __init__(self):
        self.reset()

    def reset(self):
        self.moving = False
        self.quiet_since = None

    def observe(self, now, byte_count, last_refresh):
        if byte_count >= 200_000:
            self.moving = True
            self.quiet_since = None
            return False
        if not self.moving:
            return False
        if self.quiet_since is None:
            self.quiet_since = now
        if now - self.quiet_since < 1.8:
            return False
        # If loss recovery already delivered a refresh during the pause,
        # that is enough. Do not stack another quality request on top.
        if last_refresh >= self.quiet_since:
            self.reset()
            return False
        if now - last_refresh < 5:
            return False
        self.reset()
        return True


async def quiet_quality_loop(server):
    loop = asyncio.get_running_loop()
    policy = QuietQualityRecovery()
    previous_session = None
    while True:
        await asyncio.sleep(0.25)
        session = getattr(server, '_active_session_id', None)
        if session != previous_session:
            policy.reset()
            previous_session = session
        if (server._device_disconnected.is_set() or server._active_service is None
                or server._rtcp_dest is None or server._device_silent or not server._subscribers
                or any(state.needs_key for state in server._subscribers.values())):
            policy.reset()
            continue
        now = loop.time()
        # Prune on read as well as on frame arrival; static screens may
        # produce no AUs and otherwise appear busy forever.
        volume = sum(size for ts, size in server._au_byte_window if now - ts <= 1)
        if policy.observe(now, volume, server._last_refresh_t):
            server._request_recovery_idr(reason='native-quality-settle')


def install_patch(module, token, port, parent=0, status_file=None, warm=False):
    cls = module.ScreenStreamServer
    orig_init, orig_serve, orig_refuse = cls.__init__, cls.serve, cls._refuse_request
    orig_fresh = getattr(cls, "_ensure_fresh_stream", None)
    orig_quality = getattr(cls, "_decoder_refresh_loop", None)
    original_clip_set=getattr(cls,'_clipboard_set',None)
    if hasattr(module,'PasteboardService') and original_clip_set is not None:
        async def native_clip_set(self,*,text=None,image=None):
            if image is not None:
                return await original_clip_set(self,text=text,image=image)
            return await confirmed_clipboard_text(self,text or '')
        cls._clipboard_set=native_clip_set
    # Patch only the pinned serve() bind boundary, not asyncio globally.
    # Port 0 lets the OS assign a port atomically when the server actually binds.
    if status_file is not None or port == 0:
        serve_source = textwrap.dedent(inspect.getsource(orig_serve))
        anchor = '        ssl=ssl_ctx,\n    )\n    watchdog ='
        serve_source = replace_once(serve_source, anchor,
            '        ssl=ssl_ctx,\n    )\n    _native_http_ready(self, http_server)\n    watchdog =')
        if warm:
            # A single supervisor owns SIGINT/SIGTERM across all sessions.
            # Once USB is gone, do not spend the healthy-device timeout on
            # each best-effort RPC cleanup. The tunnel and all tasks still
            # have to close before the supervisor may open another one.
            serve_source = replace_once(serve_source,
                '            await asyncio.wait_for(coro, timeout=timeout)',
                '            await asyncio.wait_for(coro, timeout=min(timeout, 2.0 if label == "stop_all_streams" and getattr(self, "_native_recovery_requested", False) else .75) if self._device_disconnected.is_set() else timeout)')
            serve_source = replace_once(serve_source,
                '        await asyncio.wait_for(self._eager_stream_start(), timeout=25.0)',
                '        await asyncio.wait_for(self._eager_stream_start(), timeout=10.0 if getattr(self, "_native_recovering", False) else 25.0)')
            serve_source = replace_once(serve_source,
                '        if not self._device_disconnected.is_set():\n            logger.debug("shutdown: releasing device media session")',
                '        if not self._device_disconnected.is_set() or getattr(self, "_native_recovery_requested", False):\n            logger.debug("shutdown: releasing device media session")')
            serve_source = replace_once(serve_source, '    stop_event = asyncio.Event()',
                                        '    stop_event = self._native_stop_event')
            serve_source = replace_once(serve_source,
                '            loop.add_signal_handler(getattr(signal, signame), _request_stop)',
                '            pass  # supervisor owns process signals')
        module._native_http_ready = lambda server, listener: publish_http_listener(server, listener, status_file)
        serve_namespace = {}
        exec(compile(serve_source, '<native-listener>', 'exec'), vars(module), serve_namespace)
        orig_serve = serve_namespace['serve']
    if hasattr(cls, '_stop_hid'):
        orig_key = cls._handle_key
        async def native_key(self, body):
            return await keyboard_report(self, body, orig_key)
        cls._handle_key = native_key
    source = textwrap.dedent(inspect.getsource(cls._serve_connection))
    anchor = '        if method == "POST" and path in ("/touch", "/button", "/key"):'
    # inspect.getsource dedent removes the class indentation: the HTTP loop
    # contains 8 spaces here. Native control routes only; reject web HID.
    insert = '''        if method == "POST" and path == "/native-input":
            body = await self._read_body(reader, headers, limit=65536)
            code, result = await _native_dispatch_job(self, body)
            status = {200: b"200 OK", 400: b"400 Bad Request", 422: b"422 Unprocessable Entity", 503: b"503 Device Not Ready"}[code]
            keep_alive = headers.get("connection", "").lower() != "close"
            conn = b"keep-alive" if keep_alive else b"close"
            writer.write(b"HTTP/1.1 " + status + b"\\r\\nContent-Type: text/plain\\r\\nContent-Length: " + str(len(result)).encode() + b"\\r\\nConnection: " + conn + b"\\r\\n\\r\\n" + result)
            await writer.drain()
            if not keep_alive:
                writer.close()
                return
            continue
        if method == "POST" and path in ("/touch", "/button", "/key"):
            _respond(writer, b"403 Native Control Only")
            await writer.drain()
            writer.close()
            return
'''
    # POST only, authenticated by the existing loopback token and Origin check.
    capture_route = r'''        if path == "/native-screenshot":
            if method != "POST" or headers.get("content-length", "0") != "0" or "transfer-encoding" in headers:
                _respond(writer, b"400 Bad Request")
                await writer.drain()
                writer.close()
                return
            code, result = await _native_capture(self)
            status = {200: b"200 OK", 409: b"409 Conflict", 503: b"503 Device Not Ready"}[code]
            content_type = b"image/png" if code == 200 else b"text/plain"
            writer.write(b"HTTP/1.1 " + status + b"\r\nContent-Type: " + content_type + b"\r\nCache-Control: no-store\r\nContent-Length: " + str(len(result)).encode() + b"\r\nConnection: close\r\n\r\n" + result)
            try:
                await asyncio.wait_for(writer.drain(), timeout=5)
            except (asyncio.TimeoutError, ConnectionError):
                pass
            finally:
                writer.close()
            return
'''
    performance_route=capture_route.replace('/native-screenshot','/native-performance').replace('_native_capture(self)','_native_performance(self)').replace('image/png','application/json')
    source = replace_once(source, anchor, performance_route + capture_route + insert + anchor)
    # Delete the now-unreachable old HID branch entirely (including old raw
    # body debug logging). Keep all other upstream endpoints unchanged.
    start = source.index(anchor, source.index('return\n', source.index('403 Native Control Only')))
    end = source.index('        # Anything else falls through', start)
    source = source[:start] + source[end:]
    # Retain upstream queue loss/keyframe recovery. Bound only the native
    # subscriber's unsent queue; never discard a delta and then decode its dependents.
    # Native clients must not display or enable input on a cached, possibly
    # stale key from before subscription. Upstream requests a fresh reset key
    # and holds dependent frames until it arrives.
    source = replace_once(source, 'queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=64)\n    queue.put_nowait(self._init_sequence)', 'queue = _native_media_queue()')
    old = '''        while True:
            msg = await queue.get()
            writer.write(f"{len(msg):x}\\r\\n".encode() + msg + b"\\r\\n")
            await writer.drain()
    except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):'''
    new = '''        writer.transport.set_write_buffer_limits(high=131072, low=32768)
        while True:
            msg = await _native_media_next(queue, reader, writer)
            if msg is None:
                break
            _native_write_media_chunk(writer, msg)
            try:
                await asyncio.wait_for(writer.drain(), timeout=1.5)
            except asyncio.TimeoutError:
                break
    except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):'''
    source = replace_once(source, old, new)
    # Audio is started lazily by the authenticated native subscriber. Bound
    # drain and check EOF during silent periods so toggling sound cannot leak subscribers.
    if 'self._audio_subscribers[queue] = None' in source:
        audio_old = '''            while True:
                msg = await queue.get()
                writer.write(f"{len(msg):x}\\r\\n".encode() + msg + b"\\r\\n")
                await writer.drain()'''
        audio_new = '''            while True:
                msg = await _native_audio_next(queue, reader, writer)
                if msg is None:
                    break
                _native_write_media_chunk(writer, msg)
                try:
                    await asyncio.wait_for(writer.drain(), timeout=1.5)
                except asyncio.TimeoutError:
                    break'''
        # Dedented upstream body: the audio subscriber's loop is nested one
        # level more deeply than the media subscriber.
        source = replace_once(source, audio_old, audio_new)
    namespace = {}
    module._native_audio_next = audio_next
    module._native_dispatch_job = dispatch_job
    module._native_capture = capture_screenshot
    module._native_performance = capture_performance
    module._native_media_next = media_next
    module._native_media_queue = NativeMediaQueue
    module._native_write_media_chunk = write_media_chunk
    exec(compile(source, '<native-http>', 'exec'), vars(module), namespace)

    def init(self, *args, **kwargs):
        orig_init(self,*args,**kwargs)
        if port == 0:
            self._http_port = 0
        self._native_keyboard_idle = None
        self._native_lock = asyncio.Lock()
        self._native_clip_lock = asyncio.Lock()
        self._native_capture_lock = asyncio.Lock()
        self._native_performance_lock = asyncio.Lock()
        self._native_touch = None
        self._native_hid_ms = 0.0

    def refuse(self, headers):
        supplied = headers.get('x-mirror-token','')
        epoch = getattr(self, '_native_epoch', None)
        session_token = token + ':' + epoch if epoch else token
        actual_port = self._http_port if port == 0 else port
        if (not actual_port or headers.get('host','').lower() != f'127.0.0.1:{actual_port}' or 'origin' in headers
                or not hmac.compare_digest(supplied.encode('utf-8'), session_token.encode('utf-8'))):
            return b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
        return orig_refuse(self, headers)

    async def serve(self, *args, **kwargs):
        async def monitor():
            while True:
                await asyncio.sleep(1)
                try:
                    os.kill(parent,0)
                except ProcessLookupError:
                    os.kill(os.getpid(),signal.SIGINT)
                    return
        task = asyncio.create_task(monitor()) if parent > 1 and not warm else None
        usb_task = None
        recovery_task = asyncio.create_task(watch_native_recovery(self, status_file)) if warm and status_file else None
        if status_file:
            serial = getattr(getattr(self, '_rsd', None), 'udid', None)
            usb_task = asyncio.create_task(watch_usb_presence(self, serial, status_file))
        tunnel_logger = logging.getLogger('pymobiledevice3.remote.userspace_tunnel')
        tunnel_handler = TunnelLossHandler(asyncio.get_running_loop(), lambda: mark_tunnel_lost(self, status_file,'USB tunnel transport interrupted'))
        tcp_logger = logging.getLogger('pymobiledevice3.remote.tunnel_service.RemotePairingTcpTunnel')
        tunnel_logger.addHandler(tunnel_handler)
        tcp_logger.addHandler(tunnel_handler)
        try:
            return await orig_serve(self,*args,**kwargs)
        finally:
            tcp_logger.removeHandler(tunnel_handler)
            tunnel_logger.removeHandler(tunnel_handler)
            keyboard_task = getattr(self, '_native_keyboard_idle', None)
            if keyboard_task is not None:
                keyboard_task.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await keyboard_task
            # Report a real upstream disconnect even if teardown won the race.
            if status_file and self._device_disconnected.is_set():
                setup_status(status_file, 'usb-lost', getattr(self,'_native_loss_reason','USB session interrupted')+'. Reconnecting automatically...',
                             session=getattr(self, '_native_epoch', None), phase=getattr(self,'_native_loss_phase','interrupted'))
            for worker in (task, usb_task, recovery_task):
                if worker:
                    worker.cancel()
                    with contextlib.suppress(asyncio.CancelledError, Exception):
                        await worker
    cls.__init__, cls._refuse_request, cls.serve = init, refuse, serve
    cls._serve_connection = namespace['_serve_connection']
    if orig_quality is not None:
        # The packaged bridge runs with --no-motion-idr; leave explicitly
        # enabled upstream motion-IDR behavior alone.
        async def quality(self):
            if self._motion_idr:
                return await orig_quality(self)
            return await quiet_quality_loop(self)
        cls._decoder_refresh_loop = quality
    if orig_fresh is not None:
        async def fresh(self, force=False):
            # New session can carry new parameter sets even on the same display.
            if self._active_service is not None and (force or self._stream_dirty):
                self._reconfigure_pending = True
            return await orig_fresh(self, force=force)
        cls._ensure_fresh_stream = fresh


def setup_status(path, state, message, port=None, session=None, phase=None):
    """Private status channel to the parent app; never includes a device ID."""
    if not path:
        return
    dest = Path(path)
    temporary = dest.with_suffix('.tmp')
    try:
        payload = dict(state=state, message=message)
        if port is not None:
            payload['port'] = port
        if session is not None:
            payload['session'] = session
        if phase is not None:
            payload['phase'] = phase
        temporary.write_text(json.dumps(payload), encoding='utf-8')
        os.chmod(temporary, 0o600)
        os.replace(temporary, dest)
    except OSError:
        LOG.warning('Could not write setup status')


def mount_failure(output):
    lower = output.lower()
    if 'developer mode is disabled' in lower or 'developermodeisnotenablederror' in lower:
        return 'Developer Mode required. Enable it in iPhone Settings > Privacy & Security, reboot and confirm, then click Reconnect.'
    return 'Developer Disk Image setup failed. Unlock and trust the iPhone, check Internet, then click Reconnect. See Bridge Log for details.'


def mount_command(udid, kernel=False):
    result = [sys.executable, '-I', '-B', '-u', '-m', 'pymobiledevice3', 'mounter', 'auto-mount', '--udid', udid]
    if kernel:
        result += ['--tunnel', f'{udid}:49151']
    return result


async def prepare_ddi(udid, args):
    # Upstream auto-mount succeeds when the correct image is already mounted;
    # never use --replace or attempt to change Developer Mode without consent.
    setup_status(args.status_file, 'mounting', 'Preparing developer services. The first DDI download may require Internet.')
    proc = await asyncio.create_subprocess_exec(*mount_command(udid, args.kernel),
                                               cwd=str(Path.home()), stdout=asyncio.subprocess.PIPE,
                                               stderr=asyncio.subprocess.STDOUT)
    task = asyncio.create_task(proc.communicate())
    deadline = time.monotonic() + 1200
    presence = USBPresence(udid)
    next_scan = time.monotonic()
    try:
        while not task.done():
            if args.parent > 1:
                try:
                    os.kill(args.parent, 0)
                except ProcessLookupError:
                    raise SystemExit('Viewer closed')
            if time.monotonic() >= deadline:
                setup_status(args.status_file, 'blocked', 'Developer Disk Image setup timed out. Check Internet and click Reconnect.')
                return 'blocked'
            if time.monotonic() >= next_scan:
                next_scan = time.monotonic() + 1
                try:
                    serials = await scan_usb_serials()
                except Exception:
                    serials = None
                if presence.absent(serials):
                    LOG.info('USB detached during developer setup; waiting for the same iPhone')
                    return 'detached'
            await asyncio.wait({task}, timeout=0.5)
        output, _ = await task
        text = output.decode('utf-8', errors='replace')
        if text:
            print(text, flush=True)
        if proc.returncode != 0:
            return await classify_mount_result(udid, text)
        return 'ready'
    finally:
        if proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
            try:
                await asyncio.wait_for(asyncio.shield(task), timeout=5)
            except (asyncio.TimeoutError, asyncio.CancelledError):
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                with contextlib.suppress(asyncio.CancelledError):
                    await task


async def classify_mount_result(udid, output):
    # Actionable Developer Mode failures must never turn into a retry loop.
    if 'Developer Mode required' in mount_failure(output):
        return 'developer-mode'
    # The mount subprocess may see a brief USBMux disappearance even if
    # the device has reappeared by the time a follow-up scan runs.
    if 'usbmux has no device matching udid' in output.lower():
        return 'detached'
    try:
        serials = await scan_usb_serials()
    except Exception:
        return 'retry'
    if normalize_usb_serial(udid) not in {normalize_usb_serial(s) for s in serials}:
        return 'detached'
    return 'retry'


async def select_usb(status_file=None, expected=None, scan=None, interval=USB_DISCOVERY_INTERVAL, stable_scans=2):
    scan = scan or scan_usb_serials
    last = None
    candidate = None
    consecutive = 0
    expected_key = normalize_usb_serial(expected) if expected else None
    while True:
        try:
            # A known target is an exact device identity, not a requirement
            # that all other USB devices be removed. Deduplicate serial aliases
            # and count consecutive successful scans by normalized identity.
            groups = {}
            for serial in sorted(await scan()):
                groups.setdefault(normalize_usb_serial(serial), []).append(serial)
            key = (expected_key if expected_key in groups else None) if expected_key is not None else (
                next(iter(groups)) if len(groups) == 1 else None)
            if key is not None:
                serial = expected if expected in groups[key] else groups[key][0]
                consecutive = consecutive + 1 if candidate == key else 1
                candidate = key
                if consecutive >= stable_scans:
                    LOG.info('Selected USB iPhone confirmed in consecutive scans')
                    return serial
                message = 'USB detected; checking connection stability.'
                phase = 'usb-seen'
            else:
                phase = 'usb-absent' if expected_key is not None else None
                candidate, consecutive = None, 0
                message = ('Waiting for the previously selected USB iPhone. USB devices visible: %d; target absent.' % len(groups) if expected
                           else 'Connect and trust exactly one USB iPhone; found %d.' % len(groups))
        except Exception as exc:
            phase = None
            candidate, consecutive = None, 0
            message = 'Waiting for USB service (%s)' % type(exc).__name__
        if message != last:
            print(message, flush=True)
            setup_status(status_file, 'waiting', 'Waiting for iPhone. ' + message, phase=phase)
            last = message
        await asyncio.sleep(interval)


async def prepare_usb(args, expected=None):
    # Keep the selected serial within this setup attempt. Repeated brief cable
    # loss does not exhaust the failure budget or require a manual reconnect.
    udid = expected
    failures = 0
    while True:
        udid = await select_usb(args.status_file, expected=udid)
        remember_target(args.status_file, udid)
        result = await prepare_ddi(udid, args)
        if result == 'ready':
            return udid
        if result == 'developer-mode':
            setup_status(args.status_file, 'blocked', mount_failure('Developer Mode is disabled'))
            return None
        if result == 'blocked':
            return None
        if result == 'detached':
            failures = 0
            setup_status(args.status_file, 'waiting', 'Waiting for iPhone. USB interrupted during setup; automatic retry.')
        else:
            failures += 1
            if failures >= 3:
                setup_status(args.status_file, 'blocked', mount_failure(''))
                return None
            setup_status(args.status_file, 'waiting', 'Waiting for iPhone. Developer setup interrupted; retrying automatically.')
        await asyncio.sleep(min(3, .10 if result == 'detached' else .3 * 2 ** failures))


def remember_target(status_file, udid):
    # A private, short-lived file only; never include a device ID in status or logs.
    if not status_file:
        return
    path = Path(status_file).with_name('target')
    temporary = path.with_suffix('.tmp')
    try:
        temporary.write_text(udid, encoding='utf-8')
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except OSError:
        LOG.warning('Could not preserve USB target for recovery')


async def until_stopped(awaitable, stop):
    task = asyncio.ensure_future(awaitable)
    stopper = asyncio.create_task(stop.wait())
    try:
        await asyncio.wait({task, stopper}, return_when=asyncio.FIRST_COMPLETED)
        if stop.is_set():
            return None
        return task.result()
    finally:
        for worker in (task, stopper):
            if not worker.done():
                worker.cancel()
        await asyncio.gather(task, stopper, return_exceptions=True)


async def wait_resume_permission(args, epoch, stop):
    """Wait for the native client to fence its old session and device operations."""
    if not args.status_file or args.parent <= 1:
        return not stop.is_set()
    path = Path(args.status_file).with_name('resume')
    while not stop.is_set():
        try:
            if path.read_text(encoding='utf-8') == epoch:
                return True
        except OSError:
            pass
        try:
            await asyncio.wait_for(stop.wait(), timeout=.05)
        except TimeoutError:
            pass
    return False


def usb_tunnel(udid):
    # The pinned upstream handle supports a custom provider. Explicitly choose
    # USB and do not silently pair or switch to a Wi-Fi/Bonjour transport.
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.remote.tunnel_service import CoreDeviceTunnelProxy
    from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel, TunnelProvider
    async def provider():
        lockdown = await create_using_usbmux(serial=udid, connection_type='USB', autopair=False)
        try:
            return TunnelProvider(await CoreDeviceTunnelProxy.create(lockdown), lockdown)
        except BaseException:
            await lockdown.close()
            raise
    return UserspaceRsdTunnel(serial=udid, provider_factory=provider)


def retryable_warm_open(exc):
    if isinstance(exc, (ConnectionError, EOFError, TimeoutError)):
        return True
    # Only transport errors from the pinned library, not authorization,
    # identity, Developer Mode, unsupported service or other setup errors.
    return type(exc).__module__ == 'pymobiledevice3.exceptions' and type(exc).__name__ in {
        'NotConnectedError', 'DeviceNotFoundError', 'NoDeviceConnectedError',
        'ConnectionFailedError', 'ConnectionFailedToUsbmuxdError', 'BadDevError',
        'ConnectionTerminatedError', 'StreamClosedError', 'RemoteXPCHandshakeTimeoutError',
    }


async def run_warm_sessions(args, server_class, udid, stop, make_tunnel=usb_tunnel):
    """One Python process, one physical device, one complete tunnel at a time.

    A verified USB loss or an explicit epoch-matched native recovery request
    constructs a fresh tunnel without remounting the developer image. Retry
    transient open failures with a bounded budget; otherwise use cold recovery.
    """
    recovering = False
    open_failures = 0
    rapid_losses = 0
    while not stop.is_set():
        epoch = uuid.uuid4().hex
        setup_status(args.status_file, 'starting', 'Connecting USB iPhone...', session=epoch, phase='usb-stable')
        tunnel = make_tunnel(udid)
        server = None
        lost = False
        opened_at = None
        ended_at = None
        # No task from this session may survive into the next one.
        before = asyncio.all_tasks()
        try:
            rsd = await asyncio.wait_for(tunnel.aopen(), timeout=12)
            actual = getattr(rsd, 'udid', None)
            if not actual or normalize_usb_serial(actual) != normalize_usb_serial(udid):
                raise RuntimeError('USB tunnel device identity mismatch')
            opened_at = time.monotonic()
            open_failures = 0
            if stop.is_set():
                return 0
            setup_status(args.status_file, 'starting', 'USB tunnel ready. Starting video...', session=epoch, phase='tunnel-ready')
            server = server_class(rsd, bind='127.0.0.1', http_port=args.port or 8766,
                                  audio_default_on=False, motion_idr=False, rctl_enabled=args.rctl)
            server._native_epoch = epoch
            server._native_stop_event = stop
            server._native_recovering = recovering
            await server.serve()
            lost = server._device_disconnected.is_set()
        except Exception as exc:
            lost = server is not None and server._device_disconnected.is_set()
            if not lost and not stop.is_set():
                # Cable chatter can interrupt tunnel establishment itself.
                # Only a successful enumeration is evidence of absence.
                try:
                    serials = await scan_usb_serials()
                    lost = normalize_usb_serial(udid) not in {normalize_usb_serial(s) for s in serials}
                except Exception:
                    pass
            if not lost and opened_at is None and not stop.is_set() and retryable_warm_open(exc):
                open_failures += 1
                if open_failures <= WARM_OPEN_RETRY_LIMIT:
                    # USB may already be present while lockdown/remoted is
                    # still reinitializing. Retry without requiring detach.
                    lost = True
                    LOG.info('Transient USB tunnel opening failure; retry %d/%d', open_failures, WARM_OPEN_RETRY_LIMIT)
            if not lost:
                LOG.warning('Warm session failed (%s); use cold recovery', type(exc).__name__)
        finally:
            ended_at = time.monotonic()
            try:
                await asyncio.wait_for(tunnel.aclose(), timeout=4)
            except Exception as exc:
                LOG.warning('Warm tunnel cleanup failed (%s); use cold recovery', type(exc).__name__)
                lost = False
            remaining = asyncio.all_tasks() - before
            for task in remaining:
                task.cancel()
            if remaining:
                _, pending = await asyncio.wait(remaining, timeout=1)
                if pending:
                    LOG.warning('Warm session still has pending tasks; use cold recovery')
                    lost = False
        if stop.is_set():
            return 0
        if not lost:
            return WARM_FALLBACK
        setup_status(args.status_file, 'usb-lost', getattr(server,'_native_loss_reason','USB session interrupted')+'. Reconnecting automatically...', session=epoch, phase=getattr(server,'_native_loss_phase','interrupted'))
        if not await wait_resume_permission(args, epoch, stop):
            return 0
        # Publish even when the same phone is already present; the viewer can
        # distinguish completed teardown from a wedged previous tunnel.
        setup_status(args.status_file, 'waiting', 'Waiting for the previously connected USB iPhone.')
        # Do not reopen on a brief attach pulse. Increase settling for rapid
        # open/loss cycles without delaying normal first-time discovery.
        quick_loss = opened_at is None or ended_at - opened_at < 3
        rapid_losses = min(5, rapid_losses + 1) if quick_loss else 0
        stable_scans = 4 + max(0, rapid_losses - 1)
        selected = await until_stopped(select_usb(args.status_file, expected=udid, stable_scans=stable_scans), stop)
        if selected is None:
            return 0
        udid = selected
        recovering = True
        LOG.info('USB available; opening a fresh tunnel without remounting DDI')
    return 0


async def warm_main(args, server_class, expected):
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop.set)
    async def monitor():
        while not stop.is_set():
            if args.parent > 1:
                try:
                    os.kill(args.parent, 0)
                except ProcessLookupError:
                    stop.set()
                    return
            await asyncio.sleep(.5)
    task = asyncio.create_task(monitor())
    try:
        setup_status(args.status_file, 'waiting', 'Waiting for one unlocked, trusted USB iPhone.')
        udid = await until_stopped(prepare_usb(args, expected=expected), stop)
        if stop.is_set():
            return 0
        if udid is None:
            return SETUP_BLOCKED
        return await run_warm_sessions(args, server_class, udid, stop)
    finally:
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
        for sig in (signal.SIGINT, signal.SIGTERM):
            loop.remove_signal_handler(sig)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--check', action='store_true')
    ap.add_argument('--port',type=int,default=0)
    ap.add_argument('--parent',type=int,default=0)
    ap.add_argument('--status-file')
    ap.add_argument('--kernel',action='store_true',help='existing USB tunnel helper on port 49151')
    ap.add_argument('--warm-reconnect',action='store_true',help='reuse runtime after USB loss or native media recovery')
    ap.add_argument('--rctl',action='store_true',help='compare receiver feedback')
    args=ap.parse_args()
    if importlib.metadata.version('pymobiledevice3') != VERSION:
        raise SystemExit('Wrong pymobiledevice3 version')
    if args.port != 0 and not 1024 <= args.port <= 65535:
        raise SystemExit('Invalid port')
    from pymobiledevice3.remote.core_device import screen_stream
    token = os.environ.pop('MIRROR_TOKEN','')
    if not args.check and len(token)<32:
        raise SystemExit('Start through the native app.')
    warm = not args.kernel and (args.warm_reconnect or args.check)
    if not args.kernel:
        # Private bridge process only; do not edit installed dependency files
        # or change USB pairing, permissions or device selection.
        from pymobiledevice3.remote.tunnel_service import RemotePairingTcpTunnel
        install_tcp_tunnel_monitor(RemotePairingTcpTunnel)
    install_patch(screen_stream, token or 'preflight-only', args.port, args.parent, args.status_file, warm=warm)
    if args.check:
        # Import the same CLI and USB discovery entrypoints used at runtime.
        # No device is accessed and no service is started by this preflight.
        from pymobiledevice3.__main__ import main as pmd_main
        from pymobiledevice3.usbmux import list_devices, create_mux
        from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel, TunnelProvider
        from pymobiledevice3.remote.tunnel_service import CoreDeviceTunnelProxy
        from pymobiledevice3.services.mobile_image_mounter import auto_mount
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot
        from pymobiledevice3.remote.core_device.app_service import AppServiceService
        from pymobiledevice3.services.dvt.instruments.sysmontap import Sysmontap
        from pymobiledevice3.lockdown import create_using_usbmux
        from pymobiledevice3.services.diagnostics import DiagnosticsService
        if not all(callable(x) for x in (pmd_main, list_devices, create_mux, UserspaceRsdTunnel.aopen, UserspaceRsdTunnel.aclose, TunnelProvider, CoreDeviceTunnelProxy.create, auto_mount, DvtProvider, Screenshot.get_screenshot, AppServiceService.launch_application,Sysmontap.create,Sysmontap.iter_processes,create_using_usbmux,DiagnosticsService.restart)):
            raise SystemExit('Missing USB/CLI entrypoints')
        print('Native bridge source and CLI compatibility PASS'); return 0
    for k in tuple(os.environ):
        if k.startswith('PYMOBILEDEVICE3_'):
            os.environ.pop(k,None)
    expected = os.environ.pop('MIRROR_EXPECTED_DEVICE', '') or None
    if warm:
        return asyncio.run(warm_main(args, screen_stream.ScreenStreamServer, expected))
    async def wait_usb():
        task = asyncio.create_task(prepare_usb(args, expected=expected))
        try:
            while not task.done():
                if args.parent > 1:
                    try: os.kill(args.parent, 0)
                    except ProcessLookupError:
                        task.cancel()
                        raise SystemExit('Viewer closed')
                await asyncio.wait({task}, timeout=1)
            return task.result()
        finally:
            if not task.done():
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError): await task
    setup_status(args.status_file, 'waiting', 'Waiting for one unlocked, trusted USB iPhone.')
    udid=asyncio.run(wait_usb())
    if udid is None:
        return SETUP_BLOCKED
    setup_status(args.status_file, 'starting', 'Developer services ready. Starting USB mirroring...')
    connection=['--tunnel',f'{udid}:49151'] if args.kernel else ['--userspace','--udid',udid]
    sys.argv[:]=['pymobiledevice3','developer','core-device','display','serve-web',*connection,
                 '--bind','127.0.0.1','--http-port',str(args.port or 8766),'--no-audio','--no-motion-idr',
                 '--rctl' if args.rctl else '--no-rctl']
    from pymobiledevice3.__main__ import main as pmd_main
    return pmd_main()

if __name__=='__main__':
    # Finder/Terminal can have an inaccessible working directory. All resource
    # paths are absolute; work from the user's home instead.
    os.chdir(Path.home())
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
