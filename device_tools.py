# /// script
# requires-python = ">=3.13,<3.14"
# dependencies = ["pymobiledevice3==11.64.0"]
# ///
"""Local device/IPA operations. Local Apple Development signing; no account passwords or cloud uploads.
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
import stat
import struct
import tempfile
import unicodedata
from datetime import datetime, timezone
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


# Local development signing uses Apple-issued profiles and existing Keychain keys.
MAX_PROFILE = 4 * 1024**2
SECURITY = '/usr/bin/security'
CODESIGN = '/usr/bin/codesign'


def entitlement_allowed(value, allowed):
    if type(value) is not type(allowed):
        return False
    if isinstance(value, str):
        return '*' not in value and (value == allowed or (allowed.endswith('*') and '*' not in allowed[:-1] and value.startswith(allowed[:-1])))
    if isinstance(value, list):
        return all(any(entitlement_allowed(item, option) for option in allowed) for item in value)
    if isinstance(value, dict):
        return all(key in allowed and entitlement_allowed(item, allowed[key]) for key, item in value.items())
    return value == allowed


def signing_profile(profile, bundle, serial, now=None):
    """Check profile metadata; iOS still verifies Apple's actual signature."""
    validate_bundle_id(bundle)
    if not isinstance(profile, dict):
        raise DeviceError('Invalid provisioning profile.')
    expiry = profile.get('ExpirationDate')
    if not isinstance(expiry, datetime):
        raise DeviceError('Provisioning profile has no valid expiration date.')
    expiry = expiry.replace(tzinfo=timezone.utc) if expiry.tzinfo is None else expiry.astimezone(timezone.utc)
    if expiry <= (now or datetime.now(timezone.utc)):
        raise DeviceError('Provisioning profile expired. Refresh it in Xcode.')
    platforms = profile.get('Platform')
    if not isinstance(platforms, list) or 'iOS' not in platforms:
        raise DeviceError('Choose an iOS development provisioning profile.')
    devices = profile.get('ProvisionedDevices')
    if not isinstance(devices, list) or not any(isinstance(d, str) and d.casefold() == serial.casefold() for d in devices):
        raise DeviceError('The provisioning profile does not authorize the connected iPhone. Register it in Xcode.')
    grants = profile.get('Entitlements')
    if not isinstance(grants, dict) or grants.get('get-task-allow') is not True:
        raise DeviceError('This signing workflow requires an iOS development profile, not a distribution or enterprise profile.')
    team = grants.get('com.apple.developer.team-identifier')
    teams = profile.get('TeamIdentifier')
    prefixes = profile.get('ApplicationIdentifierPrefix')
    app_grant = grants.get('application-identifier')
    if (not isinstance(team, str) or not re.fullmatch(r'[A-Za-z0-9]+', team)
            or not isinstance(teams, list) or team not in teams or not isinstance(prefixes, list)
            or not isinstance(app_grant, str) or '.' not in app_grant):
        raise DeviceError('Provisioning profile has invalid team or app identifier metadata.')
    prefix = app_grant.split('.', 1)[0]
    if not re.fullmatch(r'[A-Za-z0-9]+', prefix) or prefix not in prefixes:
        raise DeviceError('Provisioning profile has an invalid application identifier prefix.')
    identifier = prefix + '.' + bundle
    if not entitlement_allowed(identifier, app_grant):
        raise DeviceError('The selected profile does not authorize that bundle ID. Enter the exact bundle identifier used in Xcode.')
    certs = profile.get('DeveloperCertificates')
    if not isinstance(certs, list) or not certs or not all(isinstance(c, bytes) and c for c in certs):
        raise DeviceError('Provisioning profile contains no usable signing certificate.')
    return identifier, team, grants, {hashlib.sha1(c).hexdigest().upper() for c in certs}


def select_signing_identity(output, authorized):
    matches = set(re.findall(r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(?:Apple Development|iPhone Developer):', output, flags=re.MULTILINE))
    matches = sorted({m.upper() for m in matches} & authorized)
    if not matches:
        raise DeviceError('No matching Apple Development identity with a private key was found in Keychain. Sign in to Xcode and create or import the certificate for this profile.')
    return matches[0]


def make_entitlements(original, identifier, team, grants, allow_reduced=False):
    """Keep only profile-authorized claims; never copy all profile capabilities."""
    if not isinstance(original, dict):
        raise DeviceError('Invalid existing entitlements.')
    result = {'application-identifier': identifier, 'com.apple.developer.team-identifier': team}
    old_id = original.get('application-identifier')
    omitted = []
    for key, value in original.items():
        if key in result:
            continue
        if key == 'keychain-access-groups' and isinstance(value, list):
            groups = [identifier if group == old_id else group for group in value]
            allowed = grants.get(key, [])
            if not isinstance(allowed, list):
                allowed = []
            kept = [group for group in groups if isinstance(group, str) and any(entitlement_allowed(group, grant) for grant in allowed)]
            if len(kept) != len(groups):
                omitted.append(key)
            if kept:
                result[key] = list(dict.fromkeys(kept))
        elif key in grants and entitlement_allowed(value, grants[key]):
            result[key] = value
        else:
            omitted.append(key)
    if omitted and not allow_reduced:
        raise DeviceError('Profile does not authorize these existing capabilities: ' + ', '.join(sorted(omitted))[:900] + '. Choose a matching profile, or explicitly allow dropping unsupported capabilities (features or app data access may break).')
    for key, value in result.items():
        if key not in grants or not entitlement_allowed(value, grants[key]):
            raise DeviceError('Cannot produce profile-authorized entitlements.')
    return result, omitted


async def apple_tool(tool, *arguments, unsigned_ok=False):
    """Invoke fixed Apple tools, no shell, no passwords, bounded lifetime."""
    process = await asyncio.create_subprocess_exec(tool, *map(str, arguments),
                                                    stdin=asyncio.subprocess.DEVNULL,
                                                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                                                    cwd=str(Path.home()))
    try:
        stdout, stderr = await asyncio.wait_for(process.communicate(), 300)
    except BaseException:
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                process.kill()
            await process.wait()
        raise
    if process.returncode:
        detail = stderr.decode('utf-8', errors='replace')
        if unsigned_ok and 'code object is not signed at all' in detail.casefold():
            return b''
        raise DeviceError(Path(tool).name + ' failed: ' + ' '.join(detail.split())[:700])
    return stdout


async def existing_entitlements(path):
    raw = await apple_tool(CODESIGN, '--display', '--entitlements', '-', '--xml', path, unsigned_ok=True)
    if not raw.strip():
        return {}
    try:
        value = plistlib.loads(raw)
    except Exception as exc:
        raise DeviceError('Could not read existing code-signing entitlements.') from exc
    if not isinstance(value, dict):
        raise DeviceError('Invalid existing code-signing entitlements.')
    return value

# Read load commands solely to reject encrypted or malformed Mach-O files.
THIN_MAGICS = {b'\xce\xfa\xed\xfe': ('<', 28), b'\xcf\xfa\xed\xfe': ('<', 32),
               b'\xfe\xed\xfa\xce': ('>', 28), b'\xfe\xed\xfa\xcf': ('>', 32)}
FAT_MAGICS = {b'\xca\xfe\xba\xbe': ('>', 20), b'\xca\xfe\xba\xbf': ('>', 32),
              b'\xbe\xba\xfe\xca': ('<', 20), b'\xbf\xba\xfe\xca': ('<', 32)}


def check_macho(path):
    size = path.stat().st_size
    with path.open('rb') as f:
        magic = f.read(4)
        if magic in FAT_MAGICS:
            endian, width = FAT_MAGICS[magic]
            count_data = f.read(4)
            if len(count_data) != 4:
                raise DeviceError('Malformed universal Mach-O.')
            count = struct.unpack(endian + 'I', count_data)[0]
            if not 1 <= count <= 32 or 8 + width * count > size:
                raise DeviceError('Malformed universal Mach-O.')
            slices = []
            for _ in range(count):
                entry = f.read(width)
                offset, length = struct.unpack_from(endian + ('QQ' if width == 32 else 'II'), entry, 8)
                if offset < 8 + width * count or length < 28 or offset + length > size:
                    raise DeviceError('Malformed universal Mach-O slice.')
                slices.append((offset, length))
        elif magic in THIN_MAGICS:
            slices = [(0, size)]
        else:
            raise DeviceError('Expected a Mach-O executable in the app bundle.')
        for offset, length in slices:
            f.seek(offset)
            header = f.read(32)
            kind = THIN_MAGICS.get(header[:4])
            if kind is None:
                raise DeviceError('Malformed Mach-O slice.')
            endian, header_size = kind
            if len(header) < header_size or length < header_size:
                raise DeviceError('Truncated Mach-O header.')
            count, commands_size = struct.unpack_from(endian + 'II', header, 16)
            if count > 65536 or commands_size > min(length - header_size, 16 * 1024**2) or count * 8 > commands_size:
                raise DeviceError('Malformed Mach-O load commands.')
            f.seek(offset + header_size)
            commands = f.read(commands_size)
            cursor = 0
            for _ in range(count):
                if cursor + 8 > len(commands):
                    raise DeviceError('Truncated Mach-O load command.')
                command, length_cmd = struct.unpack_from(endian + 'II', commands, cursor)
                if length_cmd < 8 or cursor + length_cmd > len(commands):
                    raise DeviceError('Malformed Mach-O load command.')
                if command in (0x21, 0x2c):
                    if length_cmd < 20:
                        raise DeviceError('Malformed Mach-O encryption metadata.')
                    if struct.unpack_from(endian + 'I', commands, cursor + 16)[0]:
                        raise DeviceError('This IPA contains an encrypted executable. Use an authorized unencrypted development/export build; App Manager does not remove DRM.')
                cursor += length_cmd
            if cursor != commands_size:
                raise DeviceError('Malformed Mach-O load command size.')


async def extract_for_signing(path, work, bundle):
    inspect_ipa(path)
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        if len(entries) > MAX_ENTRIES or sum(i.file_size for i in entries) > MAX_EXPANDED:
            raise DeviceError('IPA exceeds signing expansion limits.')
        mains = [i.filename.rsplit('/', 1)[0] for i in entries if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', i.filename)]
        if len(mains) != 1:
            raise DeviceError('Signing requires exactly one main application bundle.')
        prefix = mains[0]
        seen = set()
        # Reject special paths even in a changed archive. Only extract the main bundle.
        for entry in entries:
            name = entry.filename.rstrip('/')
            if name != prefix and not name.startswith(prefix + '/'):
                continue
            parts = name.split('/')
            key = unicodedata.normalize('NFD', name).casefold()
            mode = entry.external_attr >> 16
            if (key in seen or any(p in ('', '.', '..') for p in parts) or '\\' in name or '\x00' in name or entry.flag_bits & 1
                    or stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR)
                    or (stat.S_ISDIR(mode) and not entry.is_dir())):
                raise DeviceError('Signing refuses unsafe, conflicting or linked archive entries.')
            seen.add(key)
            destination = work.joinpath(*parts)
            if entry.is_dir():
                destination.mkdir(parents=True, exist_ok=True)
                continue
            destination.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as source, destination.open('xb') as out:
                while chunk := source.read(TRANSFER_CHUNK):
                    out.write(chunk)
                    await asyncio.sleep(0)
            destination.chmod(0o755 if mode & 0o111 else 0o644)
    app = work.joinpath(*prefix.split('/'))
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if not isinstance(info, dict) or info.get('CFBundleIdentifier') != bundle:
        raise DeviceError('IPA changed since selection. Choose it again.')
    return app, info


def executable_path(bundle, info):
    name = info.get('CFBundleExecutable') if isinstance(info, dict) else None
    if not isinstance(name, str) or not name or name in ('.', '..') or '/' in name or '\\' in name:
        raise DeviceError('Invalid bundle executable name.')
    path = bundle / name
    if not path.is_file() or path.is_symlink():
        raise DeviceError('Bundle executable not found.')
    check_macho(path)
    path.chmod(0o755)
    return path


def code_to_sign(app, info):
    main = executable_path(app, info)
    expected = {main}
    nested = []
    for path in app.rglob('*'):
        suffix = path.suffix.casefold()
        if path.is_dir() and suffix in ('.app', '.appex', '.xpc', '.plugin', '.systemextension'):
            raise DeviceError('Nested apps and extensions require their own profiles and are not supported by this version.')
        if path.is_dir() and suffix == '.framework':
            plist = path / 'Info.plist'
            if not plist.is_file() or plist.stat().st_size > MAX_PLIST:
                raise DeviceError('Unsupported framework bundle layout.')
            data = plistlib.loads(plist.read_bytes())
            expected.add(executable_path(path, data))
            nested.append(path)
        elif path.is_file() and suffix == '.dylib':
            check_macho(path);path.chmod(0o755);expected.add(path);nested.append(path)
    for path in app.rglob('*'):
        if path.is_file() and path not in expected:
            with path.open('rb') as f:
                magic = f.read(4)
            if magic in THIN_MAGICS or magic in FAT_MAGICS:
                raise DeviceError('Unsupported additional executable in the app bundle. Sign it with its own build workflow.')
    return sorted(nested, key=lambda p: (-len(p.parts), str(p)))


async def sign_ipa(args, serial):
    if sys.platform != 'darwin':
        raise DeviceError('IPA signing requires macOS security and codesign tools.')
    source, profile_path, output = Path(args.path), Path(args.profile), Path(args.output)
    new_bundle = validate_bundle_id(args.new_bundle)
    if not profile_path.is_file() or profile_path.suffix.lower() != '.mobileprovision' or not 0 < profile_path.stat().st_size <= MAX_PROFILE:
        raise DeviceError('Choose a valid .mobileprovision file from Xcode.')
    if output.suffix.lower() != '.ipa' or output.exists() or output.is_symlink() or output.resolve() == source.resolve() or not output.parent.is_dir():
        raise DeviceError('Choose a new .ipa output filename in an existing folder. The original is never overwritten.')
    with tempfile.TemporaryDirectory(prefix='iphonemirror-sign-') as temporary:
        work = Path(temporary)
        profile_copy = work / 'selected.mobileprovision'
        with profile_path.open('rb') as f:
            profile_data = f.read(MAX_PROFILE + 1)
        if not 0 < len(profile_data) <= MAX_PROFILE:
            raise DeviceError('Provisioning profile exceeds size limit.')
        profile_copy.write_bytes(profile_data)
        emit('progress', text='Checking provisioning profile and Keychain…')
        try:
            profile = plistlib.loads(await apple_tool(SECURITY, 'cms', '-D', '-i', profile_copy))
        except plistlib.InvalidFileException as exc:
            raise DeviceError('Could not decode the provisioning profile.') from exc
        identifier, team, grants, certificates = signing_profile(profile, new_bundle, serial)
        identities = (await apple_tool(SECURITY, 'find-identity', '-v', '-p', 'codesigning')).decode('utf-8', errors='replace')
        identity = select_signing_identity(identities, certificates)
        emit('progress', text='Preparing a private copy of the IPA…')
        app, info = await extract_for_signing(source, work, args.bundle)
        nested = code_to_sign(app, info)
        original = await existing_entitlements(app)
        entitlements, omitted = make_entitlements(original, identifier, team, grants, args.allow_reduced)
        for path in nested:
            if await existing_entitlements(path):
                raise DeviceError('An embedded library or framework has its own entitlements; this signing workflow does not change them.')
        info['CFBundleIdentifier'] = new_bundle
        (app / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        (app / 'embedded.mobileprovision').write_bytes(profile_data)
        entitlements_path = work / 'entitlements.plist'
        entitlements_path.write_bytes(plistlib.dumps(entitlements))
        emit('progress', text='Signing frameworks and application with Apple Development…')
        for path in nested:
            await apple_tool(CODESIGN, '--force', '--sign', identity, '--timestamp=none', path)
        await apple_tool(CODESIGN, '--force', '--sign', identity, '--timestamp=none', '--generate-entitlement-der', '--entitlements', entitlements_path, app)
        await apple_tool(CODESIGN, '--verify', '--deep', '--strict', app)
        if await existing_entitlements(app) != entitlements:
            raise DeviceError('Signed entitlements differ from the approved set. No IPA was saved.')
        emit('progress', text='Saving signed IPA copy…')
        fd, filename = tempfile.mkstemp(prefix='.iphonemirror-', suffix='.ipa', dir=output.parent)
        os.close(fd)
        staged = Path(filename)
        try:
            with zipfile.ZipFile(staged, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
                for path in sorted(app.rglob('*')):
                    if path.is_dir():
                        continue
                    archive.write(path, path.relative_to(work).as_posix())
                    await asyncio.sleep(0)
            metadata = inspect_ipa(staged)
            if metadata['bundleID'] != new_bundle or not metadata['profile'] or not metadata['resources']:
                raise DeviceError('Signed archive validation failed. No IPA was saved.')
            os.link(staged, output)  # Atomic publication, no overwrite.
        finally:
            staged.unlink(missing_ok=True)
        emit('ipa', ipa=metadata)
        emit('progress', text='Signed copy saved locally.' + (' Some unsupported capabilities were removed with your approval.' if omitted else ''))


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
    if args.action in ('install', 'uninstall', 'sign') and not args.device:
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
        if args.action == 'sign':
            await sign_ipa(args, serial)
        elif args.action == 'install':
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
    limit = 1800 if args.action in ('install', 'sign') else 120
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
                    'Use an IPA legitimately signed for this iPhone. Choose Sign IPA with a matching development profile and Keychain identity; automatic renewal is not supported.')
        elif any(code in lower for code in ('nospace', 'notenoughspace', 'not enough space', 'disk space', 'out of space')):
            hint = 'Free storage on the iPhone before installing again.'
        elif any(code in lower for code in ('minimumosversion', 'minimum os', 'incompatible', 'unsupported architecture', 'not supported')):
            hint = 'Check that the app supports this iPhone model and iOS version.'
        elif any(code in lower for code in ('installprohibited', 'installation prohibited', 'restrictions')):
            hint = 'Check iOS installation restrictions or device-management policy.'
        else:
            hint = 'Check the original installer error below. Refresh the app list before retrying; the previous operation may have changed the device.'
        return hint + '\n\nDevice error: ' + detail
    if action == 'sign':
        return 'Could not sign the local IPA copy. Check the profile, Keychain identity and output folder.\n\nError: ' + detail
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
    parser.add_argument('action', choices=['check', 'snapshot', 'inspect', 'install', 'uninstall', 'sign'])
    parser.add_argument('--path')
    parser.add_argument('--device')
    parser.add_argument('--bundle')
    parser.add_argument('--profile')
    parser.add_argument('--output')
    parser.add_argument('--new-bundle')
    parser.add_argument('--allow-reduced', action='store_true')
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
            if args.action in ('inspect', 'install', 'sign') and not args.path:
                raise DeviceError('Choose an IPA file.')
            if args.action in ('install', 'uninstall', 'sign') and not args.bundle:
                raise DeviceError('Missing application identifier.')
            if args.action == 'sign' and not (args.profile and args.output and args.new_bundle):
                raise DeviceError('Choose a profile, new IPA output and matching bundle identifier.')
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
