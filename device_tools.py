# /// script
# requires-python = ">=3.13,<3.14"
# dependencies = ["pymobiledevice3==11.64.0"]
# ///
"""Local device/IPA operations. No signing, accounts, cloud uploads or shell commands.
The iOS installation service remains the authority on signatures and provisioning.
"""
from __future__ import annotations

import argparse
import asyncio
import contextlib
import hashlib
import importlib.metadata
import json
import os
import plistlib
import re
import sys
import uuid
import zipfile
from pathlib import Path

VERSION = '11.64.0'
EVENT_PREFIX = 'MIRROR_EVENT '
MAX_IPA = 2 * 1024**3
MAX_EXPANDED = 8 * 1024**3
MAX_ENTRIES = 100_000
MAX_PLIST = 2 * 1024**2
TRANSFER_CHUNK = 1024**2
STAGING_DIRECTORY = "/PublicStaging/pymobiledevice3"
BUNDLE_ID = re.compile(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\Z')


class DeviceError(Exception):
    pass


def emit(event, **fields):
    print(EVENT_PREFIX + json.dumps(dict(event=event, **fields), ensure_ascii=True), flush=True)


def text_value(value, default='', limit=200):
    return value[:limit] if isinstance(value, str) and value.strip() else default


def validate_bundle_id(value):
    if not isinstance(value, str) or len(value) > 255 or not BUNDLE_ID.fullmatch(value):
        raise DeviceError('Invalid application bundle identifier.')
    return value


def inspect_ipa(path):
    """Read metadata only, without extracting or executing an IPA. Fail closed on bad paths."""
    path = Path(path)
    if path.suffix.lower() != '.ipa' or not path.is_file():
        raise DeviceError('Choose an existing .ipa file.')
    size = path.stat().st_size
    if not 0 < size <= MAX_IPA:
        raise DeviceError('IPA exceeds the 2 GiB input limit or is empty.')
    try:
        with zipfile.ZipFile(path) as archive:
            entries = archive.infolist()
            if len(entries) > MAX_ENTRIES or sum(i.file_size for i in entries) > MAX_EXPANDED:
                raise DeviceError('IPA archive exceeds safe expansion limits.')
            names = set()
            plists = []
            for entry in entries:
                name = entry.filename.rstrip('/')
                parts = name.split('/')
                if (not name or name in names or any(p in ('', '.', '..') for p in parts)
                        or '\\' in name or '\x00' in name or ':' in parts[0] or entry.flag_bits & 1):
                    raise DeviceError('IPA contains an unsafe, duplicate or encrypted archive entry.')
                names.add(name)
                if len(parts) == 3 and parts[0] == 'Payload' and parts[1].endswith('.app') and parts[2] == 'Info.plist':
                    plists.append(entry)
            if len(plists) != 1 or plists[0].file_size > MAX_PLIST:
                raise DeviceError('IPA must contain one main Payload/*.app/Info.plist.')
            info = plistlib.loads(archive.read(plists[0]))
            if not isinstance(info, dict):
                raise DeviceError('Invalid application Info.plist.')
            identifier = validate_bundle_id(info.get('CFBundleIdentifier'))
            prefix = plists[0].filename.rsplit('/', 1)[0]
            executable = info.get('CFBundleExecutable')
            if (not isinstance(executable, str) or not executable or '/' in executable or '\\' in executable
                    or f'{prefix}/{executable}' not in names):
                raise DeviceError('IPA does not contain its declared main executable.')
            return dict(name=text_value(info.get('CFBundleDisplayName'), text_value(info.get('CFBundleName'), identifier)),
                        bundleID=identifier, version=text_value(info.get('CFBundleShortVersionString'), text_value(info.get('CFBundleVersion'), 'Unknown')),
                        size=size, profile=f'{prefix}/embedded.mobileprovision' in names,
                        resources=f'{prefix}/_CodeSignature/CodeResources' in names)
    except (zipfile.BadZipFile, plistlib.InvalidFileException, ValueError, RuntimeError, KeyError, OSError) as exc:
        if isinstance(exc, DeviceError):
            raise
        raise DeviceError('Could not read a valid IPA archive.') from exc


def choose_usb(devices, expected=None):
    serials = sorted({d.serial for d in devices if d.is_usb})
    if len(serials) != 1:
        raise DeviceError('Connect and trust exactly one USB iPhone; found %d.' % len(serials))
    if expected is not None and serials[0] != expected:
        raise DeviceError('The connected iPhone changed. Refresh App Manager before continuing.')
    return serials[0]


def normalize_apps(raw):
    rows = []
    for identifier, data in raw.items():
        if not isinstance(data, dict) or not isinstance(identifier, str) or len(identifier) > 255 or not BUNDLE_ID.fullmatch(identifier):
            continue
        rows.append(dict(bundleID=identifier,
                         name=text_value(data.get('CFBundleDisplayName'), text_value(data.get('CFBundleName'), identifier)),
                         version=text_value(data.get('CFBundleShortVersionString'), text_value(data.get('CFBundleVersion'), 'Unknown'))))
    return sorted(rows, key=lambda row: (row['name'].casefold(), row['bundleID']))


async def optional_value(lockdown, domain, key):
    try:
        return await asyncio.wait_for(lockdown.get_value(domain, key), 3)
    except Exception:
        return None


async def device_info(lockdown, serial):
    values = lockdown.all_values
    try:
        developer = await asyncio.wait_for(lockdown.get_developer_mode_status(), 3) if lockdown.has_developer_mode else None
    except Exception:
        developer = None
    battery = await optional_value(lockdown, 'com.apple.mobile.battery', 'BatteryCurrentCapacity')
    total = await optional_value(lockdown, 'com.apple.disk_usage', 'TotalDataCapacity')
    free = await optional_value(lockdown, 'com.apple.disk_usage', 'TotalDataAvailable')
    return dict(id=serial, name=text_value(values.get('DeviceName'), 'iPhone'),
                model=text_value(values.get('ProductType'), 'Unknown model'),
                ios=text_value(values.get('ProductVersion'), 'Unknown iOS'),
                developerMode=developer if type(developer) is bool else None,
                battery=battery if type(battery) is int and 0 <= battery <= 100 else None,
                total=total if type(total) is int and total >= 0 else None,
                free=free if type(free) is int and free >= 0 else None)


async def verified_install(lockdown, path, candidate, developer, serial, list_devices, progress):
    """Stage the original IPA via AFC, read it back, then request installation.

    A successful hash comparison proves the staged archive matches the bytes
    sent, not that Apple's signature or provisioning policy accepts it.
    Never repack, alter, sign, or retry an IPA automatically.
    """
    from pymobiledevice3.services.afc import AfcService
    from pymobiledevice3.services.installation_proxy import InstallationProxyService

    expected = candidate['size']
    remote = f'{STAGING_DIRECTORY}/{uuid.uuid4()}.ipa'
    async with AfcService(lockdown) as afc:
        await afc.makedirs(STAGING_DIRECTORY)
        try:
            local_hash = hashlib.sha256()
            with Path(path).open('rb') as source:
                start = os.fstat(source.fileno())
                if start.st_size != expected:
                    raise DeviceError('IPA changed since inspection. Choose the file again.')
                handle = await afc.fopen(remote, 'w')
                sent = 0
                try:
                    emit('progress', text='Uploading original IPA over USB…', percent=0)
                    while sent < expected:
                        chunk = source.read(min(TRANSFER_CHUNK, expected - sent))
                        if not chunk:
                            raise DeviceError('The local IPA ended early. Choose the file again.')
                        await afc.fwrite(handle, chunk)
                        local_hash.update(chunk)
                        sent += len(chunk)
                        emit('progress', text='Uploading original IPA over USB…', percent=50 * sent / expected)
                    end = os.fstat(source.fileno())
                    if (source.read(1) or end.st_size != start.st_size or end.st_mtime_ns != start.st_mtime_ns
                            or end.st_ctime_ns != start.st_ctime_ns):
                        raise DeviceError('IPA changed during upload. Choose the file again.')
                finally:
                    await afc.fclose(handle)
            info = await afc.stat(remote)
            if info.get('st_ifmt') != 'S_IFREG' or info.get('st_size') != expected:
                raise DeviceError('USB transfer verification failed: staged IPA size differs. No install was requested.')
            remote_hash = hashlib.sha256()
            read = 0
            handle = await afc.fopen(remote, 'r')
            try:
                emit('progress', text='Verifying transferred IPA (SHA-256)…', percent=50)
                while read < expected:
                    count = min(TRANSFER_CHUNK, expected - read)
                    chunk = await afc.fread(handle, count)
                    if len(chunk) != count:
                        raise DeviceError('USB transfer verification failed: staged IPA read was incomplete. No install was requested.')
                    remote_hash.update(chunk)
                    read += len(chunk)
                    emit('progress', text='Verifying transferred IPA (SHA-256)…', percent=50 + 40 * read / expected)
            finally:
                await afc.fclose(handle)
            if remote_hash.digest() != local_hash.digest() or (await afc.stat(remote)).get('st_size') != expected:
                raise DeviceError('USB transfer verification failed: staged IPA differs from the original. No install was requested.')
            choose_usb(await asyncio.wait_for(list_devices(), 5), serial)
            emit('progress', text='USB verified · iOS checking signature and installing…', percent=90)
            options = {'PackageType': 'Developer'} if developer else {}
            try:
                async with InstallationProxyService(lockdown=lockdown) as proxy:
                    await proxy.send_package('Install', options, progress, remote)
            except Exception as exc:
                raise DeviceError('USB transfer verified: staged IPA matches the original (SHA-256).\n\n'
                                  + describe_error(exc, 'install')) from exc
        finally:
            # Keep the original verification/installation error even if cleanup fails.
            with contextlib.suppress(Exception):
                await afc.rm_single(remote, force=True)


async def run_action(args):
    if args.action == 'inspect':
        emit('ipa', ipa=inspect_ipa(args.path))
        return
    from pymobiledevice3.usbmux import list_devices
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    from pymobiledevice3.services.streaming_zip_conduit import StreamingZipConduitService
    if args.action in ('install', 'uninstall') and not args.device:
        raise DeviceError('Refresh device information before changing installed apps.')
    serial = choose_usb(await asyncio.wait_for(list_devices(), 5), args.device)
    candidate = inspect_ipa(args.path) if args.action == 'install' else None
    if candidate and candidate['bundleID'] != args.bundle:
        raise DeviceError('IPA changed since inspection. Choose the file again.')
    if args.action == 'uninstall':
        validate_bundle_id(args.bundle)
    emit('progress', text='Connecting to the selected iPhone…')
    async with await asyncio.wait_for(create_using_usbmux(serial=serial, connection_type='USB', pair_timeout=20), 30) as lockdown:
        # Check both transport enumeration and the paired endpoint, never a Wi-Fi device.
        if lockdown.udid != serial:
            raise DeviceError('Device identity changed. Refresh App Manager.')
        if args.action == 'snapshot':
            info = await device_info(lockdown, serial)
            async with InstallationProxyService(lockdown=lockdown) as proxy:
                apps = normalize_apps(await proxy.get_apps(application_type='User'))
            emit('snapshot', device=info, apps=apps)
            return
        choose_usb(await asyncio.wait_for(list_devices(), 5), serial)
        def progress(percent):
            if isinstance(percent, (int, float)) and 0 <= percent <= 100:
                emit('progress', text='Installing on iPhone…' if args.action == 'install' else 'Removing app…', percent=float(percent))
        if args.action == 'install':
            if args.streaming:
                # Explicit advanced CLI mode only: streaming is not byte-for-byte
                # verification of the original archive. Never fall back automatically.
                emit('progress', text='Streaming IPA over USB (no archive readback)…')
                async with StreamingZipConduitService(lockdown) as service:
                    await service.install(Path(args.path), developer=args.developer, handler=progress)
            else:
                def verified_progress(percent):
                    if isinstance(percent, (int, float)) and 0 <= percent <= 100:
                        emit('progress', text='USB verified · iOS installing…', percent=90 + float(percent) / 10)
                await verified_install(lockdown, args.path, candidate, args.developer, serial, list_devices, verified_progress)
        elif args.action == 'uninstall':
            async with InstallationProxyService(lockdown=lockdown) as proxy:
                user_apps = await proxy.get_apps(application_type='User')
                if args.bundle not in user_apps:
                    raise DeviceError('App is not in the current user-app list. Refresh before removing it.')
                await proxy.uninstall(args.bundle, handler=progress)


async def with_parent(args):
    task = asyncio.create_task(run_action(args))
    limit = 1800 if args.action == 'install' else 120
    deadline = asyncio.get_running_loop().time() + limit
    try:
        while not task.done():
            if args.parent > 1:
                try:
                    os.kill(args.parent, 0)
                except ProcessLookupError:
                    raise DeviceError('Viewer closed. Check iPhone before retrying a change.')
            if asyncio.get_running_loop().time() >= deadline:
                raise DeviceError('Operation timed out. Refresh the app list before retrying.')
            await asyncio.wait({task}, timeout=0.5)
        await task
    finally:
        if not task.done():
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task


def describe_error(exc, action):
    """Report local error details, without dumping tracebacks or credentials.

    Keep the device's original installer code when available. Do not imply that
    every installation failure is signing-related or retry a mutation.
    """
    kind = type(exc).__name__
    if isinstance(exc, DeviceError):
        return str(exc)[:2000]
    # Exception messages are shown locally only; never include the environment,
    # traceback, pairing records or raw exception attributes.
    raw = ' '.join(str(exc).split())[:1200]
    detail = f'{kind}: {raw}' if raw else kind
    lower = raw.casefold()
    if kind in ('AppInstallError', 'StreamingZipConduitError', 'InstallCoordinationError'):
        if any(code in lower for code in ('applicationverificationfailed', '0xe8008001', '0xe8008015', '0xe8008018', 'provisioning profile', 'signature', 'code signing', 'entitlement')):
            hint = ('iOS could not verify the existing signature, provisioning profile or entitlements. '
                    'Use an IPA legitimately signed for this iPhone. App Manager cannot sign or renew it.')
        elif any(code in lower for code in ('nospace', 'notenoughspace', 'not enough space', 'disk space', 'out of space')):
            hint = 'Free storage on the iPhone before installing again.'
        elif any(code in lower for code in ('minimumosversion', 'minimum os', 'incompatible', 'unsupported architecture', 'not supported')):
            hint = 'Check that the app supports this iPhone model and iOS version.'
        elif any(code in lower for code in ('installprohibited', 'installation prohibited', 'restrictions')):
            hint = 'Check iOS installation restrictions or device-management policy.'
        else:
            hint = 'Check the original installer error below. Refresh the app list before retrying; the previous operation may have changed the device.'
        return hint + '\n\nDevice error: ' + detail
    if isinstance(exc, PermissionError):
        hint = 'The app cannot access the selected file or a required local directory. Choose a readable local IPA and check macOS Files and Folders permissions.'
    elif isinstance(exc, TimeoutError) or kind.endswith('TimeoutError'):
        hint = 'The USB operation timed out. Unlock the iPhone, check the cable and refresh before retrying.'
    elif kind in ('DeveloperModeIsNotEnabledError', 'DeveloperModeError'):
        hint = 'Enable Developer Mode on the iPhone if required by the signed app.'
    elif kind in ('NotTrustedError', 'NotPairedError', 'PasswordRequiredError', 'PasscodeRequiredError', 'PairingError', 'UserDeniedPairingError'):
        hint = 'Unlock the iPhone, accept Trust This Computer if prompted, and refresh.'
    elif kind in ('ConnectionTerminatedError', 'StreamClosedError', 'ConnectionFailedError', 'ConnectionFailedToUsbmuxdError', 'DeviceNotFoundError', 'NoDeviceConnectedError', 'NotConnectedError') or isinstance(exc, ConnectionError):
        hint = 'The USB connection was interrupted. Reconnect and refresh the installed-app list before repeating the operation.'
    elif kind in ('AfcException', 'AfcFileNotFoundError', 'AfcDeleteError'):
        hint = 'The USB file-transfer service failed. Check storage and the cable, then refresh. Do not assume the install was rolled back.'
    else:
        hint = 'Could not complete the device operation. Review the error below and refresh before retrying.'
    return hint + '\n\nError: ' + detail


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['check', 'snapshot', 'inspect', 'install', 'uninstall'])
    parser.add_argument('--path')
    parser.add_argument('--device')
    parser.add_argument('--bundle')
    parser.add_argument('--developer', action='store_true')
    parser.add_argument('--streaming', action='store_true')
    parser.add_argument('--parent', type=int, default=0)
    args = parser.parse_args(argv)
    try:
        if importlib.metadata.version('pymobiledevice3') != VERSION:
            raise DeviceError('Wrong bundled USB library version.')
        if args.action == 'check':
            from pymobiledevice3.lockdown import create_using_usbmux
            from pymobiledevice3.services.installation_proxy import InstallationProxyService
            from pymobiledevice3.services.streaming_zip_conduit import StreamingZipConduitService
            from pymobiledevice3.services.afc import AfcService
            if not all(callable(x) for x in (create_using_usbmux, InstallationProxyService.get_apps,
                                            InstallationProxyService.send_package, InstallationProxyService.uninstall,
                                            StreamingZipConduitService.install, AfcService.makedirs, AfcService.fopen,
                                            AfcService.fwrite, AfcService.fread, AfcService.fclose,
                                            AfcService.stat, AfcService.rm_single)):
                raise DeviceError('Missing device-manager library entrypoints.')
        else:
            if args.action in ('inspect', 'install') and not args.path:
                raise DeviceError('Choose an IPA file.')
            if args.action in ('install', 'uninstall') and not args.bundle:
                raise DeviceError('Missing application identifier.')
            # Never inherit a remote device override from a shell environment.
            for key in tuple(os.environ):
                if key.startswith('PYMOBILEDEVICE3_'):
                    os.environ.pop(key, None)
            asyncio.run(with_parent(args))
        emit('done')
        return 0
    except Exception as exc:
        emit('error', text=describe_error(exc, args.action))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
