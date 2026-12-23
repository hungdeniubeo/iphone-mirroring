# /// script
# requires-python = ">=3.13,<3.14"
# dependencies = ["pymobiledevice3==11.64.0"]
# ///
"""Local device/IPA operations. Apple account credentials are accepted only through a dedicated login pipe.
The iOS installation service remains the authority on signatures and provisioning.
"""
from __future__ import annotations

import argparse
from collections import deque
from contextvars import ContextVar
import time
import asyncio
import base64
import contextlib
import fcntl
import hashlib
import importlib.metadata
import io
import json
import math
import os
import plistlib
import re
import signal
import shutil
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


class XcodeAccountRequired(DeviceError):
    code = 'xcode_account_required'


class BundleIDUnavailable(DeviceError):
    code = 'bundle_id_unavailable'


class AppIDLimitReached(DeviceError):
    code = 'app_id_limit_reached'


class XcodeSetupRequired(DeviceError):
    code = 'xcode_setup_required'


class XcodeCoreDeviceUnavailable(DeviceError):
    code = 'xcode_coredevice_unavailable'


class XcodeDestinationUnavailable(DeviceError):
    code = 'xcode_destination_unavailable'


class XcodeSDKUnavailable(DeviceError):
    code = 'xcode_sdk_unavailable'


class AccountOperationFailed(DeviceError):
    code='account_operation_failed'


# These errors describe a rejected Apple provisioning request, not a
# device installation failure. Retrying the same request cannot fix them.
PROVISIONING_BLOCKERS = (AccountOperationFailed, XcodeAccountRequired, BundleIDUnavailable, AppIDLimitReached,
    XcodeSetupRequired, XcodeCoreDeviceUnavailable, XcodeDestinationUnavailable, XcodeSDKUnavailable)


class ProfileFolderRepairRequired(DeviceError):
    code = 'profile_folder_repair_required'


class ProfileNotExtended(DeviceError):
    code = 'profile_not_extended'


class PhoneRefreshUnverified(DeviceError):
    code = 'phone_refresh_unverified'


class RenewalTargetUnavailable(DeviceError):
    """The app or its matching device profile could not be read."""


def emit(event, **fields):
    print(EVENT_PREFIX + json.dumps(dict(event=event, **fields), ensure_ascii=True), flush=True)


def text_value(value, default='', limit=200):
    return value[:limit] if isinstance(value, str) and value.strip() else default


def validate_bundle_id(value):
    if not isinstance(value, str) or len(value) > 255 or not BUNDLE_ID.fullmatch(value):
        raise DeviceError('Invalid application bundle identifier.')
    return value


# Only recognized, directly embedded .appex bundles can be removed. Never
# accept a filesystem path from the UI or strip an entire PlugIns directory.
EXTENSION_FOLDERS = ('PlugIns', 'Extensions')


def extension_row(info, main, folder_name):
    if not isinstance(info, dict):
        return None
    try:
        identifier = validate_bundle_id(info.get('CFBundleIdentifier'))
    except DeviceError:
        return None
    if not identifier.startswith(main + '.'):
        return None
    ext = info.get('NSExtension')
    point = ext.get('NSExtensionPointIdentifier') if isinstance(ext, dict) else None
    return dict(bundleID=identifier, name=text_value(info.get('CFBundleDisplayName'),
                text_value(info.get('CFBundleName'), folder_name)), point=text_value(point))


def archive_extensions(archive, entries, prefix, main):
    """Bounded read-only inventory; leave malformed/unsupported bundles untouched."""
    rows = []
    candidates = []
    for entry in entries:
        if not entry.filename.startswith(prefix + '/'):
            continue
        parts = entry.filename[len(prefix)+1:].split('/')
        if len(parts) == 3 and parts[0] in EXTENSION_FOLDERS and parts[1].lower().endswith('.appex') and parts[2] == 'Info.plist':
            candidates.append(entry)
    if len(candidates) > 128 or sum(e.file_size for e in candidates) > 16*1024**2:
        return []
    names = [e.filename for e in entries]
    for entry in candidates:
        if not 0 < entry.file_size <= MAX_PLIST:
            continue
        path = entry.filename.rsplit('/', 1)[0]
        # A selected extension must not implicitly remove another executable bundle.
        if any(n.startswith(path+'/') and any(p.lower().endswith(('.app','.appex')) for p in n[len(path)+1:].split('/')) for n in names):
            continue
        try:
            row = extension_row(plistlib.loads(archive.read(entry)), main, Path(path).name)
        except (OSError, ValueError, TypeError, plistlib.InvalidFileException, zipfile.BadZipFile):
            continue
        if row:
            rows.append(row)
    return sorted((r for r in rows if sum(v['bundleID'].casefold()==r['bundleID'].casefold() for v in rows)==1),
                  key=lambda r: r['bundleID'])


def validated_removed_extensions(value):
    if value is None:
        return []
    if not isinstance(value, list) or len(value)>64:
        raise DeviceError('Choose at most 64 extensions to remove.')
    ids = [validate_bundle_id(i) for i in value]
    if len(set(i.casefold() for i in ids))!=len(ids) or sum(len(i) for i in ids)>8192:
        raise DeviceError('Invalid or duplicate extension selection.')
    return sorted(ids)


def verify_extension_selection(metadata, value):
    selected = validated_removed_extensions(value)
    if not set(selected).issubset({r['bundleID'] for r in metadata.get('extensions',[])}):
        raise DeviceError('Selected extensions are missing or no longer selectable. Choose the IPA and App Extensions again. Nothing was signed.')
    return selected


def remove_selected_extensions(app, info, value):
    """Revalidate exact IDs in the private extracted copy before any provisioning."""
    selected = validated_removed_extensions(value)
    if not selected:
        return
    found = {}
    for folder in EXTENSION_FOLDERS:
        parent = app / folder
        if not parent.is_dir() or parent.is_symlink():
            continue
        for path in parent.iterdir():
            if path.suffix.lower() != '.appex' or not path.is_dir() or path.is_symlink():
                continue
            plist = path/'Info.plist'
            if not plist.is_file() or plist.is_symlink() or not 0 < plist.stat().st_size <= MAX_PLIST:
                continue
            try:
                row = extension_row(plistlib.loads(plist.read_bytes()), info['CFBundleIdentifier'], path.name)
            except (OSError, ValueError, TypeError, plistlib.InvalidFileException):
                continue
            if row and not any(p.is_dir() and p.suffix.lower() in ('.app','.appex') for p in path.rglob('*')):
                found.setdefault(row['bundleID'].casefold(), []).append((row['bundleID'], path))
    paths = []
    for identifier in selected:
        matches=found.get(identifier.casefold(),[])
        if len(matches)!=1 or matches[0][0]!=identifier:
            raise DeviceError('Selected extension changed or is ambiguous: '+identifier+'. Choose the IPA again.')
        paths.append(matches[0][1])
    for path in paths:
        shutil.rmtree(path)
    emit('progress', text=f'Removed {len(paths)} selected extension(s) from the temporary signing copy.')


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
                        buildVersion=text_value(info.get('CFBundleVersion'),'Unknown'),
                        size=size, profile=f'{prefix}/embedded.mobileprovision' in names,
                        extensions=archive_extensions(archive, entries, prefix, identifier),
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


def select_signing_identity(output, authorized, preferred=None):
    matches = set(re.findall(r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(?:Apple Development|iPhone Developer):', output, flags=re.MULTILINE))
    matches = sorted({m.upper() for m in matches} & authorized)
    if not matches:
        raise DeviceError('No matching Apple Development identity with a private key was found in Keychain. Open Apple Accounts and create or import the certificate for this profile.')
    return preferred if preferred in matches else matches[0]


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


def xcode_account_rejected(text):
    # Inspect the complete output, before trimming diagnostics. A subsequent
    # 'No profiles found' is often just the consequence of a rejected login.
    return any(re.search(pattern,text,re.I) for pattern in (
        r'unable to log in with account',
        r'login details for account[^\n]*were rejected',
        r'authentication session (?:has )?expired',
        r'your session has expired',
        r'please (?:sign|log) in (?:again|to your apple account)',
        r'no accounts? (?:have been|has been|are) configured',
        r'no account for team',
        r'no apple accounts? (?:found|configured)',
    ))


def xcode_provisioning_blocker(text):
    """Classify explicit Apple diagnostics before selecting bounded log lines.
    'No profiles found' alone does not prove an unavailable ID or a quota.
    """
    if xcode_account_rejected(text):
        return XcodeAccountRequired
    if any(re.search(pattern,text,re.I) for pattern in (
        r'maximum number of (?:registered )?app (?:ids|identifiers)',
        r'(?:app id|app identifier) (?:registration )?limit (?:has been )?(?:reached|exceeded)',
        r'can (?:only )?register (?:up to )?\d+ app (?:ids|identifiers)',
        r'(?:cannot|can not|unable to) register more than \d+ app (?:ids|identifiers)',
    )):
        return AppIDLimitReached
    if any(re.search(pattern,text,re.I) for pattern in (
        r'(?:app|bundle) identifier[^\n]{0,350}cannot be registered[^\n]{0,250}(?:not available|unavailable|already (?:in use|registered|taken))',
        r'(?:bundle|app) identifier[^\n]{0,250}(?:is not available|is unavailable|is already in use|has already been registered)',
        r'failed registering bundle identifier[^\n]{0,500}(?:unique string|not available|already in use)',
    )):
        return BundleIDUnavailable
    return xcode_environment_blocker(text)


def xcode_environment_blocker(text):
    low=text.casefold()
    if any(s in low for s in ('dvtcoredevicecore','no locator class for device extension','dvtpluginerrordomain','loading a plug-in failed')):
        return XcodeCoreDeviceUnavailable
    if any(s in low for s in ('unable to find a device matching','no destinations','device is not available','not a valid destination','platform doesn’t match','platform does not match')):
        return XcodeDestinationUnavailable
    if any(s in low for s in ('sdk "iphoneos" cannot be located','sdk "iphoneos" not found','ios is not installed','platform is not installed','unable to find sdk','iphoneos sdk')):
        return XcodeSDKUnavailable
    if any(s in low for s in ('requires xcode','runfirstlaunch','first launch','license agreement','xcode-select: error','invalid active developer path')):
        return XcodeSetupRequired
    return None


def normalized_device_id(value):
    return value.replace('-','').casefold() if isinstance(value,str) else ''


def matching_xcode_destination(output, serial):
    """Use only the exact connected iOS device in the available section."""
    active=False;matches=set()
    for line in output.splitlines():
        heading=line.lstrip()
        if heading.startswith(('Ineligible destinations', 'Unavailable destinations', 'Destinations incompatible with')):
            active=False
        elif heading.startswith(('Available destinations', 'Destinations compatible with')):
            active=True
        if not active:continue
        platform=re.search(r'(?:\{|,)\s*platform\s*:\s*([^,}]+)',line)
        ident=re.search(r'(?:\{|,)\s*id\s*:\s*([^,}]+)',line)
        if platform and ident and platform[1].strip()=='iOS':
            found=ident[1].strip()
            if DEVICE_ID.fullmatch(found) and normalized_device_id(found)==normalized_device_id(serial):matches.add(found)
    return next(iter(matches)) if len(matches)==1 else None


async def xcode_developer_environment(environment):
    """Use a full Xcode for this subprocess only; do not change system selection."""
    env=dict(environment)
    selected=env.get('DEVELOPER_DIR','')
    if not selected:
        try:
            selected=(await apple_tool('/usr/bin/xcode-select','-p',timeout=10,environment=env)).decode().strip()
        except (DeviceError,OSError,TimeoutError,UnicodeError):pass
    path=Path(selected) if selected else None
    if path and path.suffix=='.app':path=path/'Contents/Developer'
    if not path or not (path/'Platforms/iPhoneOS.platform').is_dir():
        standard=Path('/Applications/Xcode.app/Contents/Developer')
        if (standard/'Platforms/iPhoneOS.platform').is_dir():path=standard
        else:raise XcodeSetupRequired('Full Xcode with iOS support was not found. Open Xcode, install the iOS platform, and select its Command Line Tools in Xcode Settings > Locations.')
    env['DEVELOPER_DIR']=str(path)
    return env


async def xcode_device_preflight(arguments, serial, environment):
    """Read-only checks, before requesting any Apple profile or registration."""
    env=await xcode_developer_environment(environment)
    try:
        await apple_tool(XCODEBUILD,'-checkFirstLaunchStatus',timeout=20,environment=env)
    except (DeviceError,OSError,TimeoutError) as exc:
        raise XcodeSetupRequired('Xcode first-launch setup is incomplete or unavailable. Open Xcode and finish installing components; see Signing Doctor. '+str(exc)) from exc
    try:
        await apple_tool('/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-path',timeout=20,environment=env)
    except (DeviceError,OSError,TimeoutError) as exc:
        raise XcodeSDKUnavailable('The iPhoneOS SDK is unavailable. Install iOS support in Xcode Settings > Components. '+str(exc)) from exc
    show=['-project',arguments[arguments.index('-project')+1],'-scheme','QuickProvision','-configuration','Debug','-sdk','iphoneos','-showdestinations']
    try:
        output=(await apple_tool(XCODEBUILD,*show,timeout=45,environment=env,combine_output=True)).decode('utf-8',errors='replace')
    except TimeoutError as exc:
        raise XcodeDestinationUnavailable('Xcode destination discovery timed out. Check Devices and Simulators and finish iPhone preparation.') from exc
    destination=matching_xcode_destination(output,serial)
    if not destination:
        kind=xcode_environment_blocker(output) or XcodeDestinationUnavailable
        raise kind('Xcode cannot use the selected USB iPhone as an iOS build destination. Unlock the phone, open Xcode > Window > Devices and Simulators, and complete device preparation. '+xcode_failure_detail('',output))
    return env,destination


async def provisioning_preflight(arguments, environment, allow_generic=False):
    args=list(arguments);index=args.index('-destination')+1
    serial=args[index].partition('id=')[2]
    if not DEVICE_ID.fullmatch(serial):raise XcodeDestinationUnavailable('Invalid iPhone destination.')
    emit('progress',text='Signing Doctor: checking Xcode, iOS SDK and selected iPhone…')
    try:
        env,destination=await xcode_device_preflight(args,serial,environment)
        args[index]='platform=iOS,id='+destination
    except (XcodeCoreDeviceUnavailable,XcodeDestinationUnavailable) as exc:
        if not allow_generic:raise
        # Existing managed renewal only: no device registration with a generic destination.
        # The Apple profile MUST still authorize the exact connected UDID and saved key.
        env=await xcode_developer_environment(environment)
        args[index]='generic/platform=iOS'
        args.remove('-allowProvisioningDeviceRegistration')
        emit('progress',text='Xcode cannot list this iPhone. Requesting an iOS profile for the existing registered device; its UDID and key will be validated before signing.')
    return args,env


def xcode_failure_detail(stderr, stdout):
    # Provisioning-cache warnings are often very long. Prefer actual compiler
    # and account/provisioning errors; do not hide them behind repeated warnings.
    lines=[line.strip() for line in (stderr+'\n'+stdout).splitlines() if line.strip()]
    errors=[line for line in lines if re.search(r'(^|\s)error\s*:',line,re.I)]
    # Keep the primary rejection even if Xcode prints dozens of subsequent
    # compiler/profile errors. Include the latest diagnostics after it.
    primary=next((line for line in lines if xcode_provisioning_blocker(line)),None)
    useful=list(dict.fromkeys(([primary] if primary else [])+errors[-6:]))
    if not useful:
        useful=list(dict.fromkeys(line for line in lines if not
                    ('No provisioning profile provider found' in line or 'Failed to load profile' in line)))[-6:]
    if not useful: useful=list(dict.fromkeys(lines))[-3:]
    return '\n'.join(line[:400] for line in useful)[:3000]


async def apple_tool(tool, *arguments, unsigned_ok=False, timeout=300, environment=None, combine_output=False, allow_generic=False):
    """Invoke fixed Apple tools, no shell, no passwords, bounded lifetime."""
    environment = dict(os.environ if environment is None else environment)
    environment.pop('XCODE_XCCONFIG_FILE', None)
    if tool=='/usr/bin/xcodebuild' and '-allowProvisioningUpdates' in arguments and arguments[-1]=='build':
        arguments,environment=await provisioning_preflight(arguments,environment,allow_generic)
    process = await asyncio.create_subprocess_exec(tool, *map(str, arguments),
                                                    stdin=asyncio.subprocess.DEVNULL,
                                                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                                                    cwd=str(Path.home()), env=environment, start_new_session=True)
    try:
        stdout, stderr = await asyncio.wait_for(process.communicate(), timeout)
    except BaseException:
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            await process.wait()
        raise
    if process.returncode:
        detail = stderr.decode('utf-8', errors='replace')
        if tool == '/usr/bin/xcodebuild':
            output=stdout.decode('utf-8',errors='replace')
            diagnostic=xcode_failure_detail(detail,output)
            blocker=xcode_provisioning_blocker(detail+'\n'+output)
            if blocker is XcodeAccountRequired:
                raise XcodeAccountRequired('Apple rejected or requires the Xcode account login. Sign in again in Xcode → Settings → Accounts using the original signing account.\n\n'+diagnostic)
            if blocker is BundleIDUnavailable:
                raise BundleIDUnavailable('Apple rejected this Bundle ID for the selected development team. No development profile was issued for it. No app installation was requested.\n\n'+diagnostic)
            if blocker is AppIDLimitReached:
                raise AppIDLimitReached('Apple reports an App ID registration limit. No app installation was requested.\n\n'+diagnostic)
            if blocker in (XcodeSetupRequired,XcodeCoreDeviceUnavailable,XcodeDestinationUnavailable,XcodeSDKUnavailable):
                raise blocker('Xcode environment cannot prepare an iOS profile. No app installation was requested.\n\n'+diagnostic)
            raise DeviceError('xcodebuild failed:\n'+diagnostic)
        if unsigned_ok and 'code object is not signed at all' in detail.casefold():
            return b''
        raise DeviceError(Path(tool).name + ' failed: ' + ' '.join(detail.split())[:700])
    return stdout+b"\n"+stderr if combine_output else stdout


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
    with path.open('rb') as f:
        check_macho_stream(f,path.stat().st_size)


def check_macho_stream(f,size):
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
        if path.is_dir() and suffix in ('.app', '.appex'):
            plist = path / 'Info.plist'
            if not plist.is_file() or not 0 < plist.stat().st_size <= MAX_PLIST:
                raise DeviceError('Invalid embedded app or extension Info.plist.')
            try:
                value = plistlib.loads(plist.read_bytes())
            except Exception as exc:
                raise DeviceError('Invalid embedded app or extension Info.plist.') from exc
            if not isinstance(value, dict):
                raise DeviceError('Invalid embedded app or extension Info.plist.')
            expected.add(executable_path(path, value))
            nested.append(path)
        elif path.is_dir() and suffix in ('.xpc', '.plugin', '.systemextension'):
            raise DeviceError('Unsupported embedded executable bundle: ' + path.name)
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


# Quick Install uses only Apple's supported local signing tooling. The temporary
# Xcode project is fixed code; no executable or build script from an IPA is run.
XCODEBUILD = '/usr/bin/xcodebuild'
TEAM_ID = re.compile(r'[A-Z0-9]{10}\Z')
DEVICE_ID = re.compile(r'[A-Za-z0-9-]{8,80}\Z')
IDENTITY_RE = re.compile(r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"((?:Apple Development|iPhone Developer):[^"\r\n]+)"', re.MULTILINE)


def quick_bundle_id(bundle, team, clone=None):
    validate_bundle_id(bundle)
    if not isinstance(team, str) or not TEAM_ID.fullmatch(team):
        raise DeviceError('Select a valid Apple Development team in Signing Setup.')
    # Stable per original bundle and team; never reuse the IPASigner test ID
    # for a different app. Do not silently fall back to somebody else's profile.
    if clone is not None and (not isinstance(clone,str) or not re.fullmatch(r'[0-9a-f]{32}',clone)):
        raise DeviceError('Invalid clone slot.')
    key = bundle if clone is None else bundle+'\0'+clone
    digest = hashlib.sha256(key.encode('ascii')).hexdigest()[:32]
    return f'com.iphonemirror.personal.{team.lower()}.a{digest}'


def quick_target_bundle(bundle,team,clone=None,custom=None):
    automatic=quick_bundle_id(bundle,team,clone)
    if custom is None:
        return automatic
    custom=validate_bundle_id(custom)
    if '.' not in custom:
        raise DeviceError('Enter an explicit reverse-DNS Bundle ID, such as com.example.app.')
    if clone is not None:
        raise DeviceError('Choose either a custom Bundle ID or an automatically generated separate copy.')
    return custom


def validated_version(value):
    if value is None:
        return None
    if not isinstance(value,str) or not re.fullmatch(r'[0-9]{1,9}(?:\.[0-9]{1,9}){0,2}',value):
        raise DeviceError('Version and build must contain one to three numeric components, such as 6.33.0 or 123.')
    return value


def apply_version_overrides(info,version=None,build=None):
    version=validated_version(version)
    build=validated_version(build)
    if version is not None:info['CFBundleShortVersionString']=version
    if build is not None:info['CFBundleVersion']=build


def quick_requested_bundle(args):
    if getattr(args,'new_copy',False) and getattr(args,'new_bundle',None) is not None:
        raise DeviceError('Choose either a custom Bundle ID or an automatically generated separate copy.')
    return quick_target_bundle(args.bundle,args.team,getattr(args,'clone',None),getattr(args,'new_bundle',None))


def certificate_teams(identities, pem_data, preferred=None, *, all_identities=False):
    from cryptography import x509
    from cryptography.x509.oid import NameOID
    import ssl
    valid = {fingerprint.upper(): name for fingerprint, name in IDENTITY_RE.findall(identities)}
    teams = {}
    for pem in re.findall(rb'-----BEGIN CERTIFICATE-----\s+.*?-----END CERTIFICATE-----', pem_data, re.DOTALL):
        try:
            der = ssl.PEM_cert_to_DER_cert(pem.decode('ascii'))
            fingerprint = hashlib.sha1(der).hexdigest().upper()
            if fingerprint not in valid:
                continue
            certificate = x509.load_der_x509_certificate(der)
            units = certificate.subject.get_attributes_for_oid(NameOID.ORGANIZATIONAL_UNIT_NAME)
            if len(units) != 1 or not TEAM_ID.fullmatch(units[0].value):
                continue
            team = units[0].value
            if all_identities:
                teams[(team,fingerprint)] = dict(id=team,name=valid[fingerprint][:180],identity=fingerprint)
                continue
            if (team not in teams or fingerprint == preferred
                    or (teams[team]['identity'] != preferred and fingerprint < teams[team]['identity'])):
                teams[team] = dict(id=team, name=valid[fingerprint][:180], identity=fingerprint)
        except (ValueError, UnicodeError, TypeError):
            continue
    return [teams[key] for key in sorted(teams)]


async def signing_teams(preferred=None, *, all_identities=False):
    if sys.platform != 'darwin':
        raise DeviceError('Quick Install requires macOS and Apple Development signing.')
    identities = (await apple_tool(SECURITY, 'find-identity', '-v', '-p', 'codesigning')).decode('utf-8', errors='replace')
    if not IDENTITY_RE.search(identities):
        return []
    certs = await apple_tool(SECURITY, 'find-certificate', '-a', '-p')
    return certificate_teams(identities, certs, preferred, all_identities=all_identities)


async def signing_probe(identity):
    """Exercise the same codesign/private-key path on a disposable executable.

    Do not run the probe, export keys, unlock a keychain, change any ACL, or
    collect a password. Only the OS can grant or remember key access.
    """
    with tempfile.TemporaryDirectory(prefix='iphonemirror-signing-check-') as temporary:
        probe = Path(temporary) / 'SigningCheck'
        shutil.copyfile('/usr/bin/true', probe)
        probe.chmod(0o700)
        await apple_tool(CODESIGN, '--force', '--sign', identity, '--timestamp=none',
                         '--identifier', 'local.iphonemirror.signing-check', probe)
        await apple_tool(CODESIGN, '--verify', '--strict', probe)


async def authorize_signing(team, identity):
    # Use only the exact currently selected Apple Development identity. Do not
    # allow arbitrary identities, ad-hoc signatures, or other Keychain items.
    if (not isinstance(team, str) or not TEAM_ID.fullmatch(team)
            or not isinstance(identity, str) or not re.fullmatch(r'[0-9A-F]{40}', identity)):
        raise DeviceError('Invalid signing identity. Open Signing Setup again.')
    if not any(row['id'] == team and row['identity'] == identity for row in await signing_teams(identity)):
        raise DeviceError('The selected signing identity changed. Open Signing Setup again.')
    emit('progress', text='Testing signing access. If macOS asks, choose Always Allow for codesign and this Apple Development key.')
    try:
        await signing_probe(identity)
    except (DeviceError, OSError, TimeoutError) as exc:
        raise DeviceError('Signing access test failed. Unlock your login Keychain if needed and allow codesign to use the selected Apple Development private key in the macOS dialog. Run Setup again. No IPA was signed or installed.\n\n' + str(exc)) from exc
    emit('progress', text='Signing access test passed. macOS controls future authorization.')


def profile_directories(home=None):
    home = Path.home() if home is None else Path(home)
    return [home / 'Library/Developer/Xcode/UserData/Provisioning Profiles',
            home / 'Library/MobileDevice/Provisioning Profiles']


def misplaced_ipas(home=None):
    files=[]
    for root in profile_directories(home):
        try:
            if root.is_symlink() or not root.is_dir():continue
            for path in sorted(root.iterdir())[:2048]:
                if path.suffix.casefold()=='.ipa' and not path.is_symlink() and path.is_file():
                    files.append(path)
                    if len(files)>=32:return files
        except OSError:
            continue
    return files


def recovered_ipa_root(home=None):
    home=Path.home() if home is None else Path(home)
    return home/'Library/Application Support/iPhoneMirror Unified/Recovered IPAs'


def repair_misplaced_ipas(home=None):
    # Only explicit manual consent can enter this function. Keep every byte
    # and original filename in a unique private directory; never touch profiles.
    moved=[]
    for source in misplaced_ipas(home):
        try:
            inspect_ipa(source)
        except (DeviceError,OSError,ValueError):
            continue
        root=recovered_ipa_root(home)
        root.mkdir(mode=0o700,parents=True,exist_ok=True)
        if root.is_symlink() or root.parent.is_symlink():
            raise DeviceError('Recovered IPA folder must not be a symbolic link.')
        folder=root/uuid.uuid4().hex
        folder.mkdir(mode=0o700)
        target=folder/source.name
        try:
            # No overwrite; preserve the old file if the link or unlink fails.
            os.link(source,target,follow_symlinks=False)
            if target.is_symlink() or not target.is_file():
                target.unlink(missing_ok=True)
                raise DeviceError('IPA changed while preparing recovery.')
            source.unlink()
        except OSError as exc:
            raise DeviceError('Could not move misplaced IPA safely. Original or recovered copy remains. '+str(exc)) from exc
        moved.append(target)
        emit('progress',text='Moved misplaced IPA to '+str(target))
    return moved


def cached_ipa_candidates(home=None):
    # Read only IPA metadata in the two profile folders, recovered IPAs and
    # Sideloadly-named cache directories. Never traverse unrelated app caches,
    # follow symlinks, read account databases or execute an archive.
    home=Path.home() if home is None else Path(home)
    candidates=misplaced_ipas(home)
    cache=home/'Library/Caches'
    roots=[recovered_ipa_root(home)]
    if cache.is_dir() and not cache.is_symlink():
        try:
            for path in sorted(cache.iterdir())[:2048]:
                if path.is_symlink():continue
                if path.is_dir() and 'sideloadly' in path.name.casefold():
                    roots.append(path)
                elif path.suffix.casefold()=='.ipa' and path.is_file():
                    candidates.append(path)
        except OSError:
            pass
    queue=[(p,0) for p in roots[:16]]
    visited=0
    while queue and visited<2048 and len(candidates)<128:
        root,depth=queue.pop(0)
        try:
            if root.is_symlink() or not root.is_dir():continue
            for path in root.iterdir():
                visited+=1
                if visited>2048 or len(candidates)>=128:break
                if path.is_symlink():continue
                if depth<4 and path.is_dir():queue.append((path,depth+1))
                elif path.suffix.casefold()=='.ipa' and path.is_file():candidates.append(path)
        except OSError:
            continue
    return list(dict.fromkeys(candidates))[:128]


async def cached_archive_profile(work,bundle,compatible,home=None):
    # Use only the Apple profile embedded in a matching cached IPA. Do not
    # install or re-sign arbitrary third-party cached executables.
    best=None
    decoded=0
    deadline=asyncio.get_running_loop().time()+25
    for path in cached_ipa_candidates(home):
        if decoded>=16 or asyncio.get_running_loop().time()>=deadline:break
        try:
            if inspect_ipa(path)['bundleID']!=bundle:continue
            with zipfile.ZipFile(path) as archive:
                entries=[i for i in archive.infolist() if re.fullmatch(r'Payload/[^/]+\.app/embedded\.mobileprovision',i.filename)]
                if len(entries)!=1 or not 0<entries[0].file_size<=MAX_PROFILE:continue
                data=archive.read(entries[0])
            decoded+=1
            probe=Path(work)/'cached-ipa-probe.mobileprovision'
            probe.write_bytes(data)
            profile=plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',probe,timeout=5))
            if compatible(profile) and (best is None or profile_date(profile)>best[0]):
                best=(profile_date(profile),data)
        except (DeviceError,OSError,ValueError,TypeError,KeyError,RuntimeError,TimeoutError,zipfile.BadZipFile,plistlib.InvalidFileException):
            continue
        finally:
            await asyncio.sleep(0)
    if best is None:return None
    path=Path(work)/'cached-ipa-renewal.mobileprovision'
    path.write_bytes(best[1])
    emit('progress',text='Found a newer matching profile in a local cached IPA…')
    return path


async def matching_cached_profile(bundle, team, serial, directories=None, preferred=None, newer_than=None, compatible=None):
    # Only profiles authorizing this exact generated ID, this device and a
    # locally usable certificate qualify. Prefer exact and newest profiles.
    identities = (await apple_tool(SECURITY, 'find-identity', '-v', '-p', 'codesigning')).decode('utf-8', errors='replace')
    eligible = []
    for directory in profile_directories() if directories is None else directories:
        if not directory.is_dir():
            continue
        for path in sorted(directory.glob('*.mobileprovision'))[:512]:
            try:
                if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= MAX_PROFILE:
                    continue
                profile = plistlib.loads(await apple_tool(SECURITY, 'cms', '-D', '-i', path,timeout=5))
                _, selected_team, grants, certs = signing_profile(profile, bundle, serial)
                if selected_team != team or (compatible is not None and not compatible(profile)):
                    continue
                select_signing_identity(identities, certs)
                expiry = profile['ExpirationDate']
                expiry = expiry.replace(tzinfo=timezone.utc) if expiry.tzinfo is None else expiry.astimezone(timezone.utc)
                if newer_than is not None and (expiry.timestamp() <= newer_than or preferred not in certs):
                    continue
                eligible.append((not grants['application-identifier'].endswith('*'), preferred in certs, expiry, str(path), path))
            except (DeviceError, ValueError, OSError, TypeError, KeyError, TimeoutError, plistlib.InvalidFileException):
                continue
    return max(eligible)[-1] if eligible else None


# A small, deterministic project for provisioning only. Build it but never run
# or install it. This avoids spending an additional Personal Team app slot.
QUICK_PROJECT = '''// !$*UTF8*$!
{
 archiveVersion = 1;
 classes = {};
 objectVersion = 56;
 objects = {
  A00000000000000000000001 = {isa = PBXProject; buildConfigurationList = A00000000000000000000002; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); mainGroup = A00000000000000000000003; productRefGroup = A00000000000000000000004; projectDirPath = ""; projectRoot = ""; targets = (A00000000000000000000005); };
  A00000000000000000000002 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000006); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
  A00000000000000000000003 = {isa = PBXGroup; children = (A00000000000000000000007, A00000000000000000000004); sourceTree = "<group>"; };
  A00000000000000000000004 = {isa = PBXGroup; children = (A00000000000000000000008); name = Products; sourceTree = "<group>"; };
  A00000000000000000000005 = {isa = PBXNativeTarget; buildConfigurationList = A00000000000000000000009; buildPhases = (A0000000000000000000000A); buildRules = (); dependencies = (); name = QuickProvision; productName = QuickProvision; productReference = A00000000000000000000008; productType = "com.apple.product-type.application"; };
  A00000000000000000000006 = {isa = XCBuildConfiguration; buildSettings = {}; name = Debug; };
  A00000000000000000000007 = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.objc; path = main.m; sourceTree = "<group>"; };
  A00000000000000000000008 = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = QuickProvision.app; sourceTree = BUILT_PRODUCTS_DIR; };
  A00000000000000000000009 = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000B); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
  A0000000000000000000000A = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (A0000000000000000000000C); runOnlyForDeploymentPostprocessing = 0; };
  A0000000000000000000000B = {isa = XCBuildConfiguration; buildSettings = {CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development"; CLANG_ENABLE_OBJC_ARC = YES; CURRENT_PROJECT_VERSION = 1; MARKETING_VERSION = 1.0; GENERATE_INFOPLIST_FILE = YES; IPHONEOS_DEPLOYMENT_TARGET = 17.0; PRODUCT_BUNDLE_IDENTIFIER = com.iphonemirror.placeholder; PRODUCT_NAME = "$(TARGET_NAME)"; SDKROOT = iphoneos; SUPPORTED_PLATFORMS = iphoneos; TARGETED_DEVICE_FAMILY = 1; OTHER_LDFLAGS = ("-framework", UIKit); }; name = Debug; };
  A0000000000000000000000C = {isa = PBXBuildFile; fileRef = A00000000000000000000007; };
 };
 rootObject = A00000000000000000000001;
}
'''
QUICK_SCHEME = '''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000005" BuildableName="QuickProvision.app" BlueprintName="QuickProvision" ReferencedContainer="container:QuickProvision.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>
'''


def make_provision_project(work):
    work = Path(work)
    project = work / 'QuickProvision.xcodeproj'
    schemes = project / 'xcshareddata/xcschemes'
    schemes.mkdir(parents=True, exist_ok=False)
    (project / 'project.pbxproj').write_text(QUICK_PROJECT, encoding='ascii')
    (schemes / 'QuickProvision.xcscheme').write_text(QUICK_SCHEME, encoding='ascii')
    (work / 'main.m').write_text('#import <UIKit/UIKit.h>\nint main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, nil); } }\n', encoding='ascii')
    return project


def provision_command(work, project, bundle, team=None, serial=None):
    validate_bundle_id(bundle)
    args = ['-project', str(project), '-scheme', 'QuickProvision', '-configuration', 'Debug', '-sdk', 'iphoneos',
            '-derivedDataPath', str(Path(work) / 'DerivedData'), '-quiet']
    if team is None and serial is None:  # CI smoke build, never uses an account or device.
        args += ['-destination', 'generic/platform=iOS', 'CODE_SIGNING_ALLOWED=NO']
    else:
        if not isinstance(team, str) or not TEAM_ID.fullmatch(team) or not isinstance(serial, str) or not DEVICE_ID.fullmatch(serial):
            raise DeviceError('Invalid signing team or iPhone identifier. Refresh and select the team again.')
        args += ['-destination', f'platform=iOS,id={serial}', '-allowProvisioningUpdates', '-allowProvisioningDeviceRegistration',
                 f'DEVELOPMENT_TEAM={team}', 'CODE_SIGN_STYLE=Automatic', 'CODE_SIGN_IDENTITY=Apple Development']
    args += [f'PRODUCT_BUNDLE_IDENTIFIER={bundle}', 'build']
    return args


def profile_backup_root(home=None):
    home=Path.home() if home is None else Path(home)
    return home/'Library/Application Support/iPhoneMirror Unified/Profile Cache Backups'


@contextlib.asynccontextmanager
async def fresh_profile_request(work,bundle,serial,old,home=None):
    """Temporarily isolate only older exact-family LOCAL profiles.

    Apple's documented automatic-signing cache refresh, with a reversible
    backup instead of deleting files. Never touch device profiles, account
    certificates, wildcard/other-app profiles or the developer portal.
    """
    if old is None:
        yield
        return
    home=Path.home() if home is None else Path(home)
    work=Path(work)
    root=profile_backup_root(home)
    root.mkdir(mode=0o700,parents=True,exist_ok=True)
    if root.is_symlink() or not root.resolve().is_relative_to(home.resolve()):
        raise DeviceError('Profile cache backup folder is not a safe local directory.')
    lock_fd=os.open(root/'refresh.lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
    moved=[]
    try:
        try:
            fcntl.flock(lock_fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise DeviceError('Another local profile refresh is running. Try again after it finishes.') from exc
        deadline=asyncio.get_running_loop().time()+25
        snapshot=work/'old-profile-probe.mobileprovision'
        for directory in profile_directories(home):
            if not directory.is_dir() or directory.is_symlink() or not directory.resolve().is_relative_to(home.resolve()):
                continue
            for path in sorted(directory.glob('*.mobileprovision'))[:512]:
                if len(moved)>=32 or asyncio.get_running_loop().time()>=deadline:break
                try:
                    info=path.lstat()
                    if not stat.S_ISREG(info.st_mode) or not 0<info.st_size<=MAX_PROFILE:continue
                    with path.open('rb') as stream:data=stream.read(MAX_PROFILE+1)
                    if len(data)!=info.st_size:continue
                    snapshot.write_bytes(data)
                    value=plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',snapshot,timeout=5))
                    if not (profile_preserves_authorization(value,old,bundle,serial) or profile_preserves_authorization(old,value,bundle,serial)) or profile_date(value)>profile_date(old):continue
                    # Recheck the exact file we decoded before moving it.
                    current=path.lstat()
                    if (current.st_dev,current.st_ino,current.st_size,current.st_mtime_ns)!=(info.st_dev,info.st_ino,info.st_size,info.st_mtime_ns):continue
                    if path.read_bytes()!=data:continue
                    folder=Path(tempfile.mkdtemp(prefix='profile-',dir=root))
                    backup=folder/path.name
                    journal=folder/'original.json'
                    journal.write_text(json.dumps({'original':str(path),'sha256':hashlib.sha256(data).hexdigest()}),encoding='utf-8')
                    # Atomic move on the local filesystem, into a fresh
                    # private directory. The backup survives a process crash.
                    try:
                        path.rename(backup)
                    except OSError:
                        journal.unlink(missing_ok=True)
                        folder.rmdir()
                        continue
                    moved.append((path,backup,journal,directory.resolve()))
                except (DeviceError,OSError,ValueError,TypeError,KeyError,TimeoutError,plistlib.InvalidFileException):
                    continue
        if moved:
            emit('progress',text=f'Requesting a fresh Apple profile · temporarily backed up {len(moved)} older local profile(s)…')
        yield
    finally:
        # A successful Xcode request may have recreated the same filename.
        # Never overwrite it. If restoration is blocked, keep the original
        # backup and its journal in Application Support for recovery.
        for source,backup,journal,original_parent in reversed(moved):
            try:
                if source.parent.resolve()!=original_parent or not source.parent.is_dir() or source.parent.is_symlink():
                    raise OSError('Profile cache directory changed')
                try:
                    os.link(backup,source,follow_symlinks=False)
                except FileExistsError:
                    if source.is_symlink() or not source.is_file() or source.stat().st_size!=backup.stat().st_size or source.read_bytes()!=backup.read_bytes():
                        raise
                backup.unlink()
                journal.unlink()
                backup.parent.rmdir()
            except OSError:
                emit('progress',text='Original local profile preserved in '+str(backup))
        os.close(lock_fd)


# The native installer uses direct Apple provisioning. Legacy standalone CLI
# callers can still use the Xcode provider. Never switch providers on a failure.
DIRECT_ACCOUNT = ContextVar('direct_account',default=False)
ACCOUNT_SERVICE='local.iphonemirror.unified.developer-session.v1'


class AccountSessionRequired(XcodeAccountRequired):
    code='apple_account_required'


class AccountCanceled(Exception):
    pass


def account_prompt(stage,options=None):
    """Only the explicit login action can read its dedicated anonymous pipe."""
    emit('account-prompt',code=stage,options=options or [])
    raw=sys.stdin.buffer.readline(8193)
    if len(raw)>8192 or not raw.endswith(b'\n'):raise AccountCanceled()
    reply=json.loads(raw)
    if reply is None:raise AccountCanceled()
    if not isinstance(reply,list) or not all(isinstance(x,str) for x in reply):
        raise AccountCanceled()
    return reply


def account_selection(stage,options):
    response=account_prompt(stage,options)
    if len(response)!=1 or response[0] not in [str(i) for i in range(len(options))]:
        raise AccountCanceled()
    return int(response[0])


# Remote Anisette v3 protocol reference: isideload (MIT, nab138),
# aa13fece9b77eee5f16c682a1e36d3306a9befc9. See THIRD_PARTY.md.
# Only the named operator's v3 endpoints receive provisioning material.
# Apple account credentials, SRP proof, 2FA and developer tokens never go there.
REMOTE_ANISETTE_SERVERS = {
    'remote-iloader': 'https://ani.iloader.app',
    'remote-sidestore': 'https://new.ani.sidestore.io',
}
REMOTE_ANISETTE_LIMIT=1024*1024


class RemoteAnisetteError(AccountOperationFailed):
    pass


def remote_header_value(value, limit=4096):
    if not isinstance(value,str) or not 0<len(value)<=limit or any(not 32<=ord(c)<=126 for c in value):
        raise RemoteAnisetteError('Remote Anisette returned an invalid header.')
    return value


def remote_blob(value, exact=None):
    try:
        if not isinstance(value,str) or len(value)>REMOTE_ANISETTE_LIMIT:raise ValueError()
        decoded=base64.b64decode(value,validate=True)
        if not decoded or (exact is not None and len(decoded)!=exact):raise ValueError()
        return decoded
    except (TypeError,ValueError):
        raise RemoteAnisetteError('Remote Anisette returned invalid provisioning data.') from None


def remote_state_checked(state):
    if not isinstance(state,dict) or state.get('provider') not in REMOTE_ANISETTE_SERVERS:
        raise RemoteAnisetteError('Saved Anisette provider is unavailable. Sign in again explicitly.')
    if set(state)!={'provider','identifier','adi_pb'}:
        raise RemoteAnisetteError('Saved Anisette state is invalid. Sign in again explicitly.')
    remote_blob(state['identifier'],16)
    remote_blob(state['adi_pb'])
    return dict(state)


class RemoteAccountSession:
    """Existing AppleSession fields plus the bound remote provider state."""
    def __init__(self,session,state):
        self._session=session
        self.remote_state=remote_state_checked(state)

    def __getattr__(self,name):
        return getattr(self._session,name)


class RemoteAnisetteV3:
    """V3 provider, with distinct HTTPS clients for Apple and the operator.

    Does not transmit account identity, passwords, codes or session tokens to
    the operator. No redirected requests, automatic fallback or re-provisioning.
    Client identity metadata comes from the selected provider's /v3/client_info;
    no hardcoded alternate client identity is substituted to evade rejection.
    """

    def __init__(self,provider,state=None,http_factory=None,ws_connect=None):
        if provider not in REMOTE_ANISETTE_SERVERS:
            raise RemoteAnisetteError('Unknown Anisette provider.')
        if state is not None and remote_state_checked(state)['provider']!=provider:
            raise RemoteAnisetteError('Saved Anisette provider does not match.')
        self.provider=provider
        self.origin=REMOTE_ANISETTE_SERVERS[provider]
        self.identifier=state['identifier'] if state else base64.b64encode(os.urandom(16)).decode('ascii')
        self.adi_pb=state['adi_pb'] if state else None
        raw=remote_blob(self.identifier,16)
        self.device_id=str(uuid.UUID(bytes=raw)).upper()
        self.local_user_id=hashlib.sha256(raw).hexdigest()
        self.client_info=None
        self.user_agent=None
        if http_factory is None:
            import requests
            http_factory=requests.Session
        self.remote=http_factory()
        self.apple=http_factory()
        for client in (self.remote,self.apple):
            client.trust_env=False
            client.verify=True
        self.ws_connect=ws_connect

    def _request(self,client,method,url,*,headers=None,body=None,plist=False):
        # Only methods and URLs constructed by this provider reach this point.
        try:
            with client.request(method,url,headers=headers or {},data=body,timeout=(10,30),
                                allow_redirects=False,stream=True) as response:
                if response.status_code!=200:
                    channel='Remote Anisette' if client is self.remote else 'Apple Anisette provisioning'
                    raise RemoteAnisetteError(channel+' returned HTTP '+str(int(response.status_code))+'. No retry was requested.')
                data=bytearray()
                for chunk in response.iter_content(chunk_size=16384):
                    data.extend(chunk)
                    if len(data)>REMOTE_ANISETTE_LIMIT:
                        raise RemoteAnisetteError('Anisette response exceeds size limit.')
                value=plistlib.loads(data) if plist else json.loads(data)
                if not isinstance(value,dict):raise ValueError()
                return value
        except RemoteAnisetteError:raise
        except Exception:
            raise RemoteAnisetteError('Anisette request failed. Check the selected provider, network and TLS trust.') from None

    def _load_info(self):
        if self.client_info is not None:return
        info=self._request(self.remote,'GET',self.origin+'/v3/client_info')
        self.client_info=remote_header_value(info.get('client_info'),1024)
        self.user_agent=remote_header_value(info.get('user_agent'),512)

    def _apple_headers(self):
        return {'Content-Type':'text/x-xml-plist','Accept':'text/x-xml-plist',
                'X-MMe-Client-Info':self.client_info,'User-Agent':self.user_agent,
                'X-Apple-I-MD-LU':self.local_user_id,'X-Mme-Device-Id':self.device_id,
                'Connection':'close'}

    @staticmethod
    def _apple_url(url):
        from urllib.parse import urlsplit
        try:
            parsed=urlsplit(url)
            if (parsed.scheme!='https' or parsed.hostname!='gsa.apple.com' or parsed.port not in (None,443)
                or parsed.username or parsed.password or parsed.fragment or not parsed.path.startswith('/')):
                raise ValueError()
            return url
        except (AttributeError,ValueError,TypeError):
            raise RemoteAnisetteError('Apple provisioning URL was not an authorized HTTPS endpoint.') from None

    def _apple_provision(self,url,request):
        value=self._request(self.apple,'POST',self._apple_url(url),headers=self._apple_headers(),
                            body=plistlib.dumps({'Header':{},'Request':request}),plist=True)
        response=value.get('Response')
        if not isinstance(response,dict) or ('Status' in response and (
            not isinstance(response['Status'],dict) or response['Status'].get('ec',0)!=0)):
            raise RemoteAnisetteError('Apple declined Anisette provisioning.')
        return response

    def prepare(self):
        self._load_info()
        if self.adi_pb is not None:return
        bag=self._request(self.apple,'GET','https://gsa.apple.com/grandslam/GsService2/lookup',
                          headers=self._apple_headers(),plist=True).get('urls')
        if not isinstance(bag,dict):raise RemoteAnisetteError('Apple provisioning URL list unavailable.')
        start=self._apple_url(bag.get('midStartProvisioning'))
        finish=self._apple_url(bag.get('midFinishProvisioning'))
        if self.ws_connect is None:
            import ssl
            from websockets.sync.client import connect
            self.ws_connect=lambda url:connect(url,ssl=ssl.create_default_context(),proxy=None,
                open_timeout=15,close_timeout=5,max_size=REMOTE_ANISETTE_LIMIT,compression=None)
        # Protocol order is strict. The websocket never receives Apple account
        # login credentials and cannot direct arbitrary Apple/network requests.
        expected=['GiveIdentifier','GiveStartProvisioningData','GiveEndProvisioningData','ProvisioningSuccess']
        try:
            with self.ws_connect('wss://'+self.origin.removeprefix('https://')+'/v3/provisioning_session') as ws:
                for step in expected:
                    msg=json.loads(ws.recv(timeout=30))
                    if not isinstance(msg,dict) or msg.get('result')!=step:
                        raise RemoteAnisetteError('Remote Anisette provisioning did not complete. No automatic retry.')
                    if step=='GiveIdentifier':
                        reply={'identifier':self.identifier}
                    elif step=='GiveStartProvisioningData':
                        response=self._apple_provision(start,{})
                        reply={'spim':remote_header_value(response.get('spim'),65536)}
                    elif step=='GiveEndProvisioningData':
                        cpim=remote_header_value(msg.get('cpim'),65536)
                        response=self._apple_provision(finish,{'cpim':cpim})
                        reply={key:remote_header_value(response.get(key),65536) for key in ('ptm','tk')}
                    else:
                        remote_blob(msg.get('adi_pb'))
                        self.adi_pb=msg['adi_pb']
                        break
                    ws.send(json.dumps(reply))
        except RemoteAnisetteError:raise
        except Exception:
            raise RemoteAnisetteError('Remote Anisette provisioning connection failed. No sign-in was retried.') from None

    def get_anisette(self):
        self.prepare()
        result=self._request(self.remote,'POST',self.origin+'/v3/get_headers',
                             headers={'Content-Type':'application/json'},
                             body=json.dumps({'identifier':self.identifier,'adi_pb':self.adi_pb}))
        if result.get('result')!='Headers':
            raise RemoteAnisetteError('Remote Anisette state was rejected. Sign in again explicitly with the selected provider.')
        routing=result.get('X-Apple-I-MD-RINFO')
        if not isinstance(routing,(int,str)) or not re.fullmatch(r'[0-9]{1,10}',str(routing)):
            raise RemoteAnisetteError('Remote Anisette routing information was invalid.')
        from sideload.models import AnisetteData
        return AnisetteData(machine_id=remote_header_value(result.get('X-Apple-I-MD-M')),
            one_time_password=remote_header_value(result.get('X-Apple-I-MD')),
            local_user_id=self.local_user_id,routing_info=int(routing),
            device_unique_id=self.device_id,device_serial='',device_description=self.client_info,
            locale='en_US',timezone='UTC',client_time=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))

    def export_state(self):
        return remote_state_checked({'provider':self.provider,'identifier':self.identifier,'adi_pb':self.adi_pb})


def account_store():
    # A dedicated service and Team-based item names isolate these sessions
    # from other clients. The helper is a single-operation process.
    from sideload import keychain
    keychain.SERVICE_SESSION=ACCOUNT_SERVICE
    keychain._SESSION_LABEL='Unimirror Apple Developer session'
    class UnimirrorAccountStore(keychain.KeychainStore):
        @staticmethod
        def _session_from_blob(team,data):
            session=keychain.KeychainStore._session_from_blob(team,data)
            if 'unimirror_anisette' in data:
                return RemoteAccountSession(session,data['unimirror_anisette'])
            return session

        def save_remote_session(self,team,session,state):
            # Extend the existing item atomically. Secrets go through stdin,
            # never argv, and no separate provider item can get out of sync.
            payload={'dsid':session.dsid,'gs_token':session.gs_token,
                     'token_expiry':session.token_expiry.isoformat(),
                     'account':{k:getattr(session.account,k) for k in ('first_name','last_name','email','dsid')},
                     'unimirror_anisette':remote_state_checked(state)}
            blob='b64:'+base64.b64encode(json.dumps(payload).encode()).decode()
            result=self._run_interactive(['add-generic-password','-a',team,'-s',ACCOUNT_SERVICE,
                '-l','Unimirror Apple Developer session','-w',blob,'-U'])
            if result.returncode!=0:
                raise AccountOperationFailed('Keychain could not save the selected Team session.')
    return UnimirrorAccountStore()


def configure_account_login_trust():
    """The login helper is a dedicated process. Configure trust before SDK
    imports (including requests), as the pinned sideload CLI does. Do not
    change SSL behavior in USB/lockdown operations or disable verification."""
    from sideload.trust import configure_system_trust
    configure_system_trust()


def account_client(session=None,provider=None):
    from sideload.apple.anisette import AnisetteProvider
    from sideload.apple.auth import GrandSlamClient
    from sideload.apple.developer import DeveloperServiceClient
    if provider is None:
        if isinstance(session,RemoteAccountSession):
            provider=RemoteAnisetteV3(session.remote_state['provider'],session.remote_state)
        else:
            provider=AnisetteProvider()
    if session is None:
        class StagedLogin(GrandSlamClient):
            # This adapter is tested against the pinned SDK's round boundaries.
            # No raw requests, headers, server response or credentials are logged.
            stage='Preparing authentication'

            def _login_round(self, *args, **kwargs):
                self.stage='Preparing Apple authentication'
                return super()._login_round(*args, **kwargs)

            def _client_parameters(self):
                data,cpd=super()._client_parameters()
                if isinstance(provider,RemoteAnisetteV3):
                    cpd.pop('X-Apple-I-SRL-NO',None)
                return data,cpd

            def _gsa_headers(self,data):
                headers=super()._gsa_headers(data)
                if isinstance(provider,RemoteAnisetteV3):
                    headers['User-Agent']=provider.user_agent
                    headers['X-MMe-Client-Info']=provider.client_info
                return headers

            def _two_factor_headers(self,*args,**kwargs):
                headers=super()._two_factor_headers(*args,**kwargs)
                if isinstance(provider,RemoteAnisetteV3):
                    # Keep the provider's identity consistent across 2FA.
                    for key in ('X-Apple-Client-App-Name','X-Apple-I-Client-Bundle-Id','X-Apple-AK-Context-Type'):
                        headers.pop(key,None)
                    headers['X-MMe-Client-Info']=provider.client_info
                    headers['User-Agent']=provider.user_agent
                return headers

            def _post_plist(self, body, headers):
                self.stage={'init':'Password challenge (init)',
                            'complete':'Password proof (complete)',
                            'apptokens':'Developer session token'}.get(body.get('o'),'Apple authentication')
                return super()._post_plist(body,headers)

            def _request_two_factor_push(self, *args, **kwargs):
                self.stage='Two-factor code delivery'
                return super()._request_two_factor_push(*args,**kwargs)

            def _validate_security_code(self, *args, **kwargs):
                self.stage='Two-factor code verification'
                return super()._validate_security_code(*args,**kwargs)

            def _request_app_session(self, *args, **kwargs):
                self.stage='Developer session token'
                return super()._request_app_session(*args,**kwargs)

            def authenticate(self,*args,**kwargs):
                try:
                    return super().authenticate(*args,**kwargs)
                except (AccountCanceled,AccountOperationFailed):
                    raise
                except Exception as exc:
                    raise account_error(exc,login=True,stage=self.stage) from None

        client=StagedLogin(provider)
        client.http.trust_env=False
        client.http.verify=True
        return client
    if isinstance(provider,RemoteAnisetteV3):
        class RemoteDeveloper(DeveloperServiceClient):
            def _anisette_headers(self):
                headers=super()._anisette_headers()
                headers.pop('X-Apple-I-SRL-NO',None)
                return headers
        return RemoteDeveloper(session,provider)
    return DeveloperServiceClient(session,provider)


def login_failure_reason(exc):
    """Extract only known categories and bounded decimal status codes.

    SDK exceptions may contain Apple response bodies or arbitrary exception
    text. Never return that text, even for an unrecognized server response.
    """
    chain=[]
    cause=exc
    while cause is not None and len(chain)<8:
        chain.append(type(cause).__name__)
        cause=cause.__cause__
    if any(k in chain for k in ('SSLError','SSLCertVerificationError','CertificateError')):
        return ('TLS certificate verification failed. Check macOS date/time and system trust, '
                'and whether a network filter intercepts Apple HTTPS. Certificate checks remain enabled.')
    if any(k in chain for k in ('Timeout','ConnectTimeout','ReadTimeout','TimeoutError')):
        return 'The Apple request timed out. Check the connection and try again later.'
    if any(k in chain for k in ('ConnectionError','ProxyError','NameResolutionError','NewConnectionError')):
        return 'Could not connect to Apple. Check internet connectivity, DNS and any network filters.'
    if type(exc).__name__!='AuthError':
        return None
    raw=str(exc)
    if raw.startswith('Apple rejected the Apple ID or password.'):
        return ('Apple rejected the password proof (Apple error -22406). '
                'Web sign-in may still succeed. Check the account address and use its normal password.')
    if raw.startswith("Apple rejected this Mac's anisette data (MID is invalid)."):
        return ('Apple rejected this Mac’s local authentication data (Apple error -80009). '
                'Check Apple Account in macOS System Settings and automatic date/time.')
    if raw.startswith('Apple is rate limiting the '):
        return 'Apple is rate limiting sign-in (HTTP 429). Wait 30–60 minutes before trying once.'
    match=re.match(r'^Grand Slam authentication failed with Apple error (-?[0-9]{1,10})(?=[ .(]|$)',raw)
    if match:
        return ('Apple rejected this authentication request (Apple error '+match.group(1)+'). '
                'Check Apple security prompts; this code alone does not prove the password is incorrect.')
    match=re.match(r"^Apple's (?:Grand Slam service answered|Grand Slam service failed with|trusted device code push failed with|security code validation failed with) HTTP ([1-5][0-9]{2})(?=[.: ]|$)",raw)
    if match:
        code=match.group(1)
        return ('Apple authentication returned HTTP '+code+'. '+
                ('Apple service is unavailable. Try again later.' if code.startswith('5') else
                 'Check Apple security prompts and your connection. No automatic retry.'))
    if raw.startswith('Apple requires an authentication step sideload does not support:'):
        return ('Apple requested a challenge this client cannot handle. '
                'Complete any security or account prompts on your trusted device or Apple’s website.')
    if raw.startswith(('The Grand Slam server proof did not match','The Grand Slam negotiation hash did not match',
                       'The Grand Slam server returned an invalid SRP challenge')):
        return 'Apple’s cryptographic authentication response could not be verified. Sign-in stopped safely.'
    if raw.startswith(('The Grand Slam response has no Response dictionary','The Grand Slam ',"Apple's Grand Slam ")):
        return 'Apple returned an unexpected authentication response. This client may require a compatibility update.'
    if raw.startswith("Could not reach Apple's Grand Slam service:"):
        return 'Could not reach the Apple authentication service. Check your connection.'
    return 'Apple did not complete authentication. The provider returned an unclassified response.'


def account_error(exc,login=False,stage=None):
    # Never echo raw SDK exceptions, server responses or identifiers.
    kind=type(exc).__name__
    if kind=='AppIDQuotaExceededError':return AppIDLimitReached('Apple declined a new App ID because the account reached its limit.')
    if kind=='BundleIdentifierUnavailableError':return BundleIDUnavailable('Apple declined this Bundle ID for the selected Team.')
    if kind in ('AuthError','SessionExpiredError') and not login:
        return AccountSessionRequired('Sign in again to the original Team in Apple Accounts.')
    messages={
        'AnisetteError':'Local Apple authentication services are unavailable on this Mac. Check Apple Account in System Settings and automatic date/time.',
        'TwoFactorError':'Apple could not verify the code. Check your trusted device and try again.',
        'SessionExpiredError':'The Apple session expired. Please sign in again.',
        'InvalidCertificateRequestError':'Apple declined the certificate request. No existing certificate was revoked.',
        'AccountLimitError':'Apple declined the request because the account reached a limit.',
        'KeychainError':'Keychain could not save or read the item. Check Keychain access and rescan before retrying.',
        'ModuleNotFoundError':'This build lacks the Apple Account client. Use a full Unimirror build.',
        'DeveloperAPIError':'Apple Developer services rejected the request. Check Team access, agreements and limits.',
    }
    reason=(login_failure_reason(exc) if login else None) or messages.get(kind,'Apple Account operation failed. Check your connection and Keychain, then check the account again.')
    if login and stage:
        reason='Stage: '+stage+'\n\n'+reason
    return AccountOperationFailed(reason)


def account_code():
    answer=account_prompt('verification')
    if len(answer)!=1 or not re.fullmatch(r'[0-9]{6}',answer[0]):
        raise AccountCanceled()
    return answer[0]


def create_account_identity(client,team,store):
    from sideload.signing import csr
    from sideload.config import AppPaths
    from sideload.cli import _package_p12
    from cryptography import x509
    from cryptography.x509.oid import NameOID
    from cryptography.hazmat.primitives.serialization import Encoding
    key=csr.generate_private_key()
    name=csr.make_machine_name()
    issued=client.create_development_certificate(csr.create_csr(key,name),name,team)
    cert=x509.load_pem_x509_certificate(issued.certificate_pem)
    units=cert.subject.get_attributes_for_oid(NameOID.ORGANIZATIONAL_UNIT_NAME)
    if len(units)!=1 or units[0].value!=team.identifier:
        raise AccountOperationFailed('The issued certificate belongs to a different Team.')
    with tempfile.TemporaryDirectory(prefix='unimirror-enroll-') as tmp:
        root=Path(tmp)
        paths=AppPaths(root,root/'accounts',root/'installs',root/'logs',root/'cache')
        archive,secret=_package_p12(issued.certificate_pem,key,paths)
        try:
            store.import_identity(str(archive),secret,team.identifier)
        finally:
            archive.unlink(missing_ok=True)
    return hashlib.sha1(cert.public_bytes(Encoding.DER)).hexdigest().upper()


def active_session(session):
    return session is not None and session.token_expiry>datetime.now(timezone.utc)


LOGIN_PROVIDERS={'local':'Local Anisette','remote-iloader':'iLoader Anisette v3',
                 'remote-sidestore':'SideStore Anisette v3'}
LOGIN_CHOICES=('auto-local','auto-remote',*LOGIN_PROVIDERS)


def matching_account_session(store, email, team_ids):
    """Only prefer a saved provider when its account matches this login.

    Team ids are local hint(s), never authentication credentials. Expired
    session tokens are not used for login; their provider binding can be.
    """
    if not isinstance(team_ids,(list,tuple)):
        return None
    seen=set()
    for team in team_ids[:32]:
        if not isinstance(team,str) or not TEAM_ID.fullmatch(team) or team in seen:
            continue
        seen.add(team)
        session=store.load_session(team)
        if session is None:
            continue
        saved_email=getattr(getattr(session,'account',None),'email',None)
        if isinstance(saved_email,str) and saved_email.strip().casefold()==email.strip().casefold():
            return session
    return None


def login_provider_order(choice,saved):
    """No third-party use without the user's explicit remote permission."""
    if choice not in LOGIN_CHOICES:
        raise AccountOperationFailed('Invalid authentication preference.')
    remembered=(saved.remote_state['provider'] if isinstance(saved,RemoteAccountSession)
                else 'local' if saved is not None else None)
    if choice=='auto-local':
        return ['local']
    if choice=='auto-remote':
        # When explicitly allowed, use a verified account's prior provider
        # first. For new accounts prefer the v3 providers, then local macOS.
        order=list(REMOTE_ANISETTE_SERVERS)+['local']
        if remembered in order:
            order.remove(remembered)
            order.insert(0,remembered)
        return order
    return [choice]


def local_login_preflight():
    from sideload.apple.anisette import AnisetteProvider
    # Verify that macOS can produce a local header set. The SDK obtains a
    # fresh OTP for the actual Apple authentication request.
    AnisetteProvider().get_anisette()


def choose_login_provider(choice,saved):
    """Select one provider before any Apple account authentication request.

    Auto may skip unavailable *metadata* providers before provisioning or
    password proof. Never switch provider or replay credentials after
    Apple authentication begins, even on HTTP 503.
    """
    order=login_provider_order(choice,saved)
    automatic=choice.startswith('auto-')
    failed=[]
    for mode in order:
        emit('progress',text='Checking '+LOGIN_PROVIDERS[mode]+'…')
        if mode=='local':
            if automatic:
                try:
                    local_login_preflight()
                except Exception:
                    failed.append(LOGIN_PROVIDERS[mode])
                    continue
            return mode,None
        state=(saved.remote_state if isinstance(saved,RemoteAccountSession)
               and saved.remote_state['provider']==mode else None)
        provider=RemoteAnisetteV3(mode,state)
        if automatic:
            try:
                # /client_info is a metadata-only request. Do not start
                # device provisioning or log in until the provider is chosen.
                provider._load_info()
            except RemoteAnisetteError:
                failed.append(LOGIN_PROVIDERS[mode])
                for client in (provider.remote,provider.apple):
                    with contextlib.suppress(Exception):client.close()
                continue
        emit('progress',text='Preparing '+LOGIN_PROVIDERS[mode]+'…')
        # Provision exactly one provider. Once this begins, do not retry
        # through another device/provider on any Apple or remote error.
        try:
            provider.prepare()
        except RemoteAnisetteError as exc:
            raise AccountOperationFailed(LOGIN_PROVIDERS[mode]+': '+str(exc)) from None
        return mode,provider
    raise AccountOperationFailed('No permitted Anisette provider is ready. Checked: '+
                                 ', '.join(failed)+'. Review Advanced authentication settings.')




async def account_action(args):
    stage='Preparing macOS trust and Keychain'
    try:
        if args.action=='account-login':
            configure_account_login_trust()
        store=account_store()
        if args.action=='account-logout':
            if not TEAM_ID.fullmatch(args.team or ''):raise AccountCanceled()
            store.delete_session(args.team)
            return
        stage='Preparing Apple Account client'
        requested=getattr(args,'auth_provider','local')
        provider=None
        if requested=='auto':
            # A single native sign-in form supplies the explicit preference
            # along with credentials, all through the private stdin pipe.
            entry=account_prompt('signin')
            try:
                if len(entry)!=3 or not entry[0].strip() or not entry[1] or entry[2] not in LOGIN_CHOICES:
                    raise AccountCanceled()
                saved=(matching_account_session(store,entry[0],getattr(args,'account_team',[]))
                       if entry[2] not in ('auto-local','local') else None)
                mode,provider=choose_login_provider(entry[2],saved)
                auth=account_client(provider=provider) if provider is not None else account_client()
                stage='Apple sign-in'
                emit('progress',text='Signing in with Apple · '+LOGIN_PROVIDERS[mode]+'…')
                try:
                    session=auth.authenticate(entry[0].strip(),entry[1],account_code)
                except AccountOperationFailed as exc:
                    raise AccountOperationFailed('Provider: '+LOGIN_PROVIDERS[mode]+'\n\n'+str(exc)+
                        '\n\nNo alternate provider was tried. Review Advanced authentication settings before a new sign-in.') from None
            finally:
                entry.clear()
        else:
            # Keep the explicit CLI contract used by prior integrations.
            mode=requested
            if mode not in LOGIN_PROVIDERS:raise AccountOperationFailed('Invalid authentication provider.')
            if mode!='local':
                emit('progress',text='Preparing selected Remote Anisette v3 provider…')
                provider=RemoteAnisetteV3(mode)
                provider.prepare()
            auth=account_client(provider=provider) if provider is not None else account_client()
            entry=account_prompt('credentials')
            try:
                if len(entry)!=2 or not entry[0].strip() or not entry[1]:raise AccountCanceled()
                stage='Apple sign-in'
                emit('progress',text='Signing in with Apple…')
                session=auth.authenticate(entry[0].strip(),entry[1],account_code)
            finally:
                entry.clear()
        if not active_session(session):raise AccountSessionRequired('Apple did not return an active session.')
        stage='Loading Apple Developer Teams'
        client=account_client(session,provider=provider) if provider is not None else account_client(session)
        teams=[t for t in client.fetch_teams() if TEAM_ID.fullmatch(t.identifier)]
        if not teams:raise AccountOperationFailed('No developer Team available. Check your Apple Developer agreements.')
        labels=[f'{text_value(t.name)} · {t.identifier}'+(' · Personal' if t.is_free else '') for t in teams]
        team=teams[0] if requested=='auto' and len(teams)==1 else teams[account_selection('team',labels)]
        stage='Checking local signing keys'
        local=[r for r in await signing_teams(all_identities=True) if r['id']==team.identifier]
        if local:
            labels=[r['name']+' · '+r['identity'][-8:] for r in local]
            chosen=local[account_selection('identity',labels)] if len(local)>1 else local[0]
        else:
            account_selection('create',[team.identifier])
            emit('progress',text='Requesting an Apple Development certificate…')
            stage='Creating development certificate'
            fingerprint=create_account_identity(client,team,store)
            chosen=next((r for r in await signing_teams(fingerprint)
                         if r['id']==team.identifier and r['identity']==fingerprint),None)
            if not chosen:raise AccountOperationFailed('Certificate issued but not available for signing. Check Keychain before requesting another.')
        stage='Saving Apple session in Keychain'
        if provider is not None:
            state=provider.export_state()
            store.save_remote_session(team.identifier,session,state)
        else:
            store.save_session(team.identifier,session)
        saved=store.load_session(team.identifier)
        if not active_session(saved) or saved.dsid!=session.dsid or saved.gs_token!=session.gs_token:
            raise AccountOperationFailed('Keychain did not confirm the saved Team session. Check access before retrying.')
        if provider is not None and (not isinstance(saved,RemoteAccountSession) or saved.remote_state!=state):
            raise AccountOperationFailed('Keychain did not confirm the selected Anisette provider.')
        emit('teams',teams=[chosen])
    except AccountCanceled:
        emit('account-canceled')
    except (AccountOperationFailed,AccountSessionRequired):
        raise
    except Exception as exc:
        raise account_error(exc,login=True,stage=stage) from None


def direct_profile_data(bundle,team_id,serial,renewing):
    if not TEAM_ID.fullmatch(team_id) or not DEVICE_ID.fullmatch(serial):
        raise AccountOperationFailed('Invalid Apple Team or connected device.')
    validate_bundle_id(bundle)
    try:
        session=account_store().load_session(team_id)
        if not active_session(session):
            raise AccountSessionRequired('Open Apple Accounts and sign in to the original Team '+team_id+'.')
        client=account_client(session)
        team=next((t for t in client.fetch_teams() if t.identifier==team_id),None)
        if team is None:raise AccountSessionRequired('This account cannot use the original Team '+team_id+'.')
        app=next((a for a in client.fetch_app_ids(team) if a.bundle_identifier==bundle),None)
        if renewing and not app:
            raise AccountOperationFailed('The original App ID is unavailable. No new ID was requested.')
        if not any(normalized_device_id(d.identifier)==normalized_device_id(serial) for d in client.fetch_devices(team)):
            if renewing:raise AccountOperationFailed('The original Team does not list this iPhone. Check device registration.')
            device=client.register_device('Unimirror iPhone',serial,team)
            if normalized_device_id(device.identifier)!=normalized_device_id(serial):
                raise AccountOperationFailed('Apple did not confirm the selected iPhone.')
        if app is None:
            app=client.add_app_id('Unimirror '+hashlib.sha256(bundle.encode()).hexdigest()[:16],bundle,team)
        if app.bundle_identifier!=bundle:raise AccountOperationFailed('Apple returned a different Bundle ID.')
        profile=client.fetch_provisioning_profile(app,team)
        if profile.team_identifier!=team_id or not 0<len(profile.data)<=MAX_PROFILE:
            raise AccountOperationFailed('Apple did not issue a usable profile for the requested Team.')
        return profile.data
    except (AccountOperationFailed,AccountSessionRequired):
        raise
    except Exception as exc:
        raise account_error(exc) from None


async def direct_profile(work,bundle,team,serial,preferred,newer_than,compatible):
    emit('progress',text='Requesting an Apple development profile for Team '+team+'…')
    data=direct_profile_data(bundle,team,serial,newer_than is not None)
    path=Path(work)/('account-'+uuid.uuid4().hex+'.mobileprovision')
    with path.open('xb') as out:out.write(data)
    value=plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',path))
    _,actual_team,_,certs=signing_profile(value,bundle,serial)
    if actual_team!=team or (preferred and preferred not in certs):
        raise AccountOperationFailed('The Apple profile is incompatible with the selected Team or key. Nothing was installed.')
    if newer_than is not None and profile_date(value).timestamp()<=newer_than:
        raise ProfileNotExtended('Apple has not issued a newer profile yet. The installed app was left unchanged.')
    if compatible and not compatible(value):
        raise AccountOperationFailed('The Apple profile is incompatible with the installed app. Nothing was installed.')
    return path


async def get_quick_profile(work, bundle, team, serial, preferred=None, newer_than=None, compatible=None,
                            repair=False, cached_only=False, renewal_base=None):
    if not any(t['id'] == team for t in await signing_teams(preferred)):
        raise DeviceError('The selected development team no longer has a valid Keychain identity. Open Signing Setup.')
    async def find_cached():
        return await matching_cached_profile(bundle,team,serial,preferred=preferred,newer_than=newer_than,compatible=compatible)
    cached=await find_cached()
    if cached is not None:
        emit('progress',text='Using a matching, unexpired local profile…')
        return cached
    if compatible is not None and newer_than is not None:
        cached=await cached_archive_profile(work,bundle,compatible)
        if cached is not None:return cached
    if cached_only:
        raise DeviceError('No newer compatible profile is in the local cache. Re-signing the IPA would still need one from Apple.')
    if DIRECT_ACCOUNT.get():
        return await direct_profile(work,bundle,team,serial,preferred,newer_than,compatible)
    if repair:
        repair_misplaced_ipas()
    emit('progress',text='Requesting a development profile through Xcode…')
    project=make_provision_project(work)
    profile=Path(work)/'DerivedData/Build/Products/Debug-iphoneos/QuickProvision.app/embedded.mobileprovision'
    build_error=None
    async with fresh_profile_request(work,bundle,serial,renewal_base):
        try:
            await apple_tool(XCODEBUILD,*provision_command(work,project,bundle,team,serial),timeout=600,allow_generic=newer_than is not None)
        except DeviceError as exc:
            build_error=exc
    # Xcode may obtain an Apple profile successfully and then fail another
    # build step. Recover that valid profile instead of rebuilding blindly.
    if newer_than is not None or build_error is not None or not profile.is_file():
        cached=await find_cached()
        if cached is not None:
            emit('progress',text='Recovered a matching profile from the Xcode cache…')
            return cached
    if profile.is_file():
        if build_error is None:return profile
        # Even a failed build can leave an embedded profile; validate before use.
        try:
            if not profile.is_symlink() and 0<profile.stat().st_size<=MAX_PROFILE:
                value=plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',profile))
                _,actual_team,_,certs=signing_profile(value,bundle,serial)
                if actual_team==team and (newer_than is None or (preferred in certs and profile_date(value).timestamp()>newer_than)) and (compatible is None or compatible(value)):
                    return profile
        except (DeviceError,OSError,ValueError,TypeError,KeyError,plistlib.InvalidFileException):
            pass
    if build_error is not None:
        # Cache recovery above is still allowed even after authentication
        # failed. If none is usable, do not prompt for an unrelated IPA move
        # or try another signing request with the same rejected account.
        if isinstance(build_error,PROVISIONING_BLOCKERS):
            raise build_error
        misplaced=misplaced_ipas()
        if misplaced and not repair and newer_than is not None:
            raise ProfileFolderRepairRequired('Xcode could not issue a profile. IPA archives in its profile folder may contribute. Move them only with explicit consent, then retry.\n\n'+str(build_error)) from build_error
        raise DeviceError('Xcode did not issue a usable profile. Check the actual error below.\n\n'+str(build_error)) from build_error
    raise DeviceError('Xcode did not produce a device provisioning profile. Check account and device settings.')


def rename_profile_compatible(profile,base,bundle,serial,team,identity,identifier):
    """Do not reduce the current profile's authorization or expiry on rename."""
    try:
        actual,actual_team,grants,certs=signing_profile(profile,bundle,serial)
        return (actual==identifier and actual_team==team and identity in certs
                and profile_preserves_authorization(base,profile,bundle,serial)
                and profile_date(profile)>=profile_date(base))
    except (DeviceError,ValueError,TypeError,KeyError,OverflowError):
        return False


async def prepare_rename_profile(work,args,bundle,serial):
    """Use the Apple-issued profile already installed on this phone first."""
    compatible=lambda profile:rename_profile_compatible(
        profile,args.rename_base,bundle,serial,args.team,args.preferred_identity,args.expected_identifier)
    async def check(path):
        try:
            if path.is_symlink() or not path.is_file() or not 0<path.stat().st_size<=MAX_PROFILE:
                return False
            return compatible(plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',path)))
        except (DeviceError,OSError,ValueError,TypeError,KeyError,TimeoutError,plistlib.InvalidFileException):
            return False
    data=getattr(args,'rename_profile_data',None)
    if isinstance(data,bytes) and 0<len(data)<=MAX_PROFILE and compatible(args.rename_base):
        path=Path(work)/'device-rename.mobileprovision'
        path.write_bytes(data)
        if await check(path):
            emit('progress',text='Reusing the iPhone’s valid signing profile · no Xcode provisioning needed.')
            return path
        path.unlink(missing_ok=True)
    path=Path(await get_quick_profile(work,bundle,args.team,serial,preferred=args.preferred_identity,compatible=compatible))
    if not await check(path):
        raise DeviceError('Rename requires an unexpired profile with the original certificate, application identifier and authorization, without shortening expiry. Nothing was installed.')
    return path


async def quick_install(args, serial, list_devices, connect, progress):
    if sys.platform != 'darwin':
        raise DeviceError('Quick Install requires macOS and Apple Development signing.')
    target_bundle = quick_requested_bundle(args)
    version=validated_version(getattr(args,'version_override',None))
    build=validated_version(getattr(args,'build_override',None))
    if not args.approve_provisioning:
        raise DeviceError('Confirm Quick Install and Apple provisioning before continuing.')
    preferred = getattr(args, 'preferred_identity', None)
    if preferred is not None:
        if not isinstance(preferred, str) or not re.fullmatch(r'[0-9A-F]{40}', preferred):
            raise DeviceError('Invalid signing identity. Open Signing Setup again.')
        if not any(row['id'] == args.team and row['identity'] == preferred for row in await signing_teams(preferred)):
            raise DeviceError('The selected signing identity changed. Open Signing Setup again.')
    metadata=inspect_ipa(args.path)
    if metadata['bundleID'] != args.bundle:
        raise DeviceError('IPA changed since inspection. Choose it again.')
    removed=verify_extension_selection(metadata,getattr(args,'remove_extensions',None))
    with tempfile.TemporaryDirectory(prefix='iphonemirror-quick-') as temporary:
        root = Path(temporary)
        signed = root / 'signed.ipa'
        signing = argparse.Namespace(path=args.path, profile=None, output=str(signed), bundle=args.bundle,
                                     new_bundle=target_bundle, allow_reduced=args.allow_reduced,
                                     renew_after=getattr(args, 'renew_after', None),
                                     renew_identifier=getattr(args, 'renew_identifier', None),
                                     display_name=getattr(args,'display_name',None),
                                     version_override=version,build_override=build,remove_extensions=removed)
        rename_base=getattr(args,'rename_base',None)
        guard=getattr(args,'renewal_guard',None)
        if guard is not None:
            base=guard[2]
            signing.recovery_validator=lambda p:profile_preserves_authorization(base,p,target_bundle,serial)
        rename_profile=None
        if rename_base is not None:
            choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            rename_profile=await prepare_rename_profile(root,args,target_bundle,serial)
            signing.rename_base=rename_base
            signing.rename_identifier=args.expected_identifier
        async def provide_profile(work):
            if rename_profile is not None:
                return rename_profile
            choose_usb(await asyncio.wait_for(list_devices(), 5), serial)
            return await get_quick_profile(work, target_bundle, args.team, serial, preferred=preferred, newer_than=signing.renew_after,
                                           cached_only=getattr(args,'cached_only',False),compatible=getattr(signing,'recovery_validator',None))
        candidate = await sign_ipa(signing, serial, profile_provider=provide_profile, required_team=args.team, report=False, preferred_identity=preferred)
        if not candidate or candidate['bundleID'] != target_bundle or not candidate['profile'] or not candidate['resources'] or (version is not None and candidate.get('version')!=version) or (build is not None and candidate.get('buildVersion')!=build):
            raise DeviceError('Local signing did not produce the expected IPA. No install was requested.')
        choose_usb(await asyncio.wait_for(list_devices(), 5), serial)
        # Xcode can restart device services while provisioning. Open a new
        # paired USB session instead of retaining the pre-signing connection.
        async with await asyncio.wait_for(connect(serial=serial, connection_type='USB', pair_timeout=20), 30) as lockdown:
            if lockdown.udid != serial:
                raise DeviceError('Device identity changed. Refresh App Manager.')
            if getattr(lockdown,'has_developer_mode',False) and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
                raise DeviceError('Enable Developer Mode before installing.')
            if getattr(args,'renew_after',None) is None:
                from pymobiledevice3.services.installation_proxy import InstallationProxyService
                async with InstallationProxyService(lockdown=lockdown) as proxy:
                    installed=await proxy.get_apps(application_type='User')
                if getattr(args,'require_existing',False):
                    existing=installed.get(target_bundle)
                    if not isinstance(existing,dict) or text_value(existing.get('CFBundleShortVersionString'),'Unknown')!=args.expected_version or text_value(existing.get('CFBundleVersion'),'Unknown')!=args.expected_build:
                        raise DeviceError('Installed app or build changed. Nothing was installed.')
                    if candidate.get('signingIdentifier')!=args.expected_identifier or candidate.get('signingIdentity')!=args.preferred_identity:
                        raise DeviceError('Rename: Xcode selected a different signing certificate or application identifier. Nothing was installed.')
                    if candidate.get('version')!=args.expected_version or candidate.get('buildVersion')!=args.expected_build or candidate.get('name')!=args.display_name:
                        raise DeviceError('Rename: signed IPA name, version or build differs from the request. Nothing was installed.')
                if target_bundle in installed:
                    if getattr(args,'clone',None) is not None:
                        raise DeviceError('Clone ID is already installed. Nothing was overwritten.')
                    profiles=await read_device_profiles(lockdown)
                    if getattr(args,'require_existing',False):
                        current=ensure_managed_rename_identity(target_bundle,installed[target_bundle],profiles,serial,args.team,candidate)
                        if rename_base is not None and not rename_profile_compatible(candidate.get('renameProfile'),current,target_bundle,serial,args.team,preferred,args.expected_identifier):
                            raise DeviceError('Rename: installed profile changed during preparation. Nothing was installed. Refresh and try again.')
                    else:
                        validate_quick_replacement(target_bundle,installed[target_bundle],profiles,serial,args.team,candidate)
            guard=getattr(args,'renewal_guard',None)
            replacing=False
            check=None
            if guard is not None:
                from pymobiledevice3.services.installation_proxy import InstallationProxyService
                expected_version,expected_expiry,base,record,archive=guard
                async def check():
                    if library_entry(serial,target_bundle)!=(record,archive):
                        raise DeviceError('Saved renewal record changed. Nothing was installed.')
                    async with InstallationProxyService(lockdown=lockdown) as proxy:
                        current_apps=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
                    meta=current_apps.get(target_bundle,{})
                    actual=next((r for r in normalize_apps(current_apps) if r['bundleID']==target_bundle),None)
                    ps=await read_device_profiles(lockdown)
                    current=latest_matching_profile(matching_device_profiles(target_bundle,meta,ps),target_bundle,serial,meta)
                    if (not actual or actual['version']!=expected_version or text_value(meta.get('CFBundleVersion'),'Unknown')!=record_build(record,archive)
                            or current is None or profile_date(current).timestamp()!=expected_expiry or not same_profile_family(base,current,target_bundle,serial)
                            or candidate.get('signingIdentity')!=record['identity'] or candidate.get('signingIdentifier')!=record['identifier']
                            or candidate.get('version')!=expected_version or candidate.get('buildVersion')!=record_build(record,archive)):
                        raise DeviceError('Installed renewal target, profile or signed build changed. Nothing was installed.')
                    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
                await check();replacing=True
            elif getattr(args,'renew_after',None) is None:
                replacing=target_bundle in installed
                before={key:installed[target_bundle].get(key) for key in RECOVERY_LOOKUP_FIELDS} if replacing else {}
                async def check():
                    async with InstallationProxyService(lockdown=lockdown) as proxy:
                        now=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
                    if (target_bundle in now)!=replacing or (replacing and {key:now[target_bundle].get(key) for key in RECOVERY_LOOKUP_FIELDS}!=before):
                        raise DeviceError('Installed app changed during upload. Nothing was installed.')
                    if replacing:
                        ps=await read_device_profiles(lockdown)
                        if getattr(args,'require_existing',False):
                            current=ensure_managed_rename_identity(target_bundle,now[target_bundle],ps,serial,args.team,candidate)
                            if rename_base is not None and not rename_profile_compatible(candidate.get('renameProfile'),current,target_bundle,serial,args.team,preferred,args.expected_identifier):
                                raise DeviceError('Rename: profile changed during upload. Nothing was installed.')
                        else:validate_quick_replacement(target_bundle,now[target_bundle],ps,serial,args.team,candidate)
            emit('progress', text='Signed copy ready · installing over verified USB…')
            await verified_install(lockdown, signed, candidate, True, serial, list_devices, progress,before_install=check,upgrade=replacing)
            from pymobiledevice3.services.installation_proxy import InstallationProxyService
            await verify_installed_candidate(lockdown,InstallationProxyService,candidate,serial,require_profile=guard is not None)
        return candidate


def validate_quick_replacement(bundle,metadata,profiles,serial,team,candidate):
    saved=library_entry(serial,bundle)
    if saved:
        record,_=saved
        if record['team']!=team or record['identity']!=candidate.get('signingIdentity') or record['identifier']!=candidate.get('signingIdentifier'):
            raise DeviceError('The installed managed app uses another signing identity. Nothing was overwritten.')
        ensure_managed_rename_identity(bundle,metadata,profiles,serial,team,candidate)
    else:
        ensure_custom_replacement(bundle,metadata,profiles,serial,team,candidate)


def ensure_custom_replacement(bundle,metadata,profiles,serial,team,candidate):
    if metadata.get('IsAppStoreVendable') is True:
        raise DeviceError('Custom Bundle ID belongs to an App Store app. Nothing was overwritten.')
    current=latest_matching_profile(matching_device_profiles(bundle,metadata,profiles),bundle,serial,metadata)
    if current is None:
        raise DeviceError('Existing custom Bundle ID has no unambiguous development profile. Nothing was overwritten.')
    identifier,old_team,_,certificates=profile_family(current,bundle,serial)
    # When the installed signer is ambiguous, only a singleton candidate set
    # can prove a same-certificate replacement.
    required=required_signer_certificates(current,metadata)
    if old_team!=team or identifier!=candidate.get('signingIdentifier') or required!={candidate.get('signingIdentity')}:
        raise DeviceError('Custom Bundle ID belongs to a different or ambiguous signing identity. Nothing was overwritten.')


def ensure_managed_rename_identity(bundle,metadata,profiles,serial,team,candidate):
    """Managed rename only: an authorized certificate set is not a signer.
    Keep the recorded signing key and exact installed application identifier,
    reject contradictory device evidence, and let iOS validate the update.
    The generic custom-ID replacement policy remains unchanged.
    """
    if not isinstance(metadata,dict) or metadata.get('IsAppStoreVendable') is True or metadata.get('iTunesMetadata'):
        raise DeviceError('Rename requires a managed development app, not an App Store app. Nothing was overwritten.')
    matches=matching_device_profiles(bundle,metadata,profiles)
    current=latest_matching_profile(matches,bundle,serial,metadata)
    if current is None:
        raise DeviceError('Rename: no compatible installed development profile or signing certificate. Nothing was overwritten.')
    identifier,old_team,_,certs=profile_family(current,bundle,serial)
    identity=candidate.get('signingIdentity')
    if old_team!=team or identifier!=candidate.get('signingIdentifier'):
        raise DeviceError('Rename: Apple Team or application identifier differs from the saved installation. Nothing was overwritten.')
    if identity not in certs:
        raise DeviceError('Rename: the original saved signing certificate is not authorized by the installed profile. Restore that Apple Development key. Nothing was overwritten.')
    # A known exact device fingerprint is stronger evidence than a manifest.
    # If iOS reports only a display name, require the saved certificate to be
    # authorized by every matching profile, not just the newest one.
    reported=metadata.get('SignerIdentity')
    if isinstance(reported,str) and re.fullmatch(r'(?:[0-9A-F]{40}|[0-9A-F]{64})',reported.strip().upper()):
        reported=reported.strip().upper()
        for profile in matches:
            exact={hashlib.sha1(c).hexdigest().upper() for c in profile.get('DeveloperCertificates',[])
                   if reported in (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())}
            if exact and exact!={identity}:
                raise DeviceError('Rename: iPhone reports a different signing certificate. Nothing was overwritten.')
        if not any(reported in (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())
                   for c in current['DeveloperCertificates'] if hashlib.sha1(c).hexdigest().upper()==identity):
            raise DeviceError('Rename: iPhone signing fingerprint cannot be matched to the saved key. Nothing was overwritten.')
    elif any(identity not in profile_family(p,bundle,serial)[3] for p in matches):
        raise DeviceError('Rename: the saved signing certificate is not authorized by all matching profiles. Nothing was overwritten.')
    return current


def validated_display_name(value):
    if value is None:
        return None
    if not isinstance(value,str):
        raise DeviceError('Invalid app display name.')
    value=value.strip()
    if not value:
        return None
    if len(value)>80 or any(unicodedata.category(c) in ('Cc','Cs') for c in value) or len(value.encode('utf-8'))>240:
        raise DeviceError('Use an app display name up to 80 characters without control characters.')
    return value


async def apply_display_name(app,info,value):
    name=validated_display_name(value)
    if name is None:
        return
    # Change the display label in the temporary signing copy only. Preserve
    # other localized strings; parse old-style .strings using Apple's plutil.
    info['CFBundleDisplayName']=name
    for path in sorted(app.glob('*.lproj/InfoPlist.strings')):
        if path.is_symlink() or not path.is_file() or not 0<path.stat().st_size<=MAX_PLIST:
            raise DeviceError('Cannot safely update a localized app display name.')
        try:
            data=plistlib.loads(path.read_bytes())
        except (plistlib.InvalidFileException,ValueError):
            data=plistlib.loads(await apple_tool('/usr/bin/plutil','-convert','xml1','-o','-',path))
        if not isinstance(data,dict):
            raise DeviceError('Invalid localized InfoPlist.strings.')
        data['CFBundleDisplayName']=name
        path.write_bytes(plistlib.dumps(data,fmt=plistlib.FMT_BINARY))


def issued_profile_evidence(profile, entitlements=None):
    uuid_value=profile.get('UUID')
    evidence={'expiry':profile_date(profile).timestamp()}
    if isinstance(uuid_value,str) and re.fullmatch(r'[0-9a-fA-F-]{36}',uuid_value):evidence['uuid']=uuid_value
    if isinstance(entitlements,dict):
        evidence['entitlementsSHA256']=hashlib.sha256(plistlib.dumps(entitlements,fmt=plistlib.FMT_BINARY,sort_keys=True)).hexdigest()
    return evidence


class InstallReadbackUnverified(DeviceError):
    code='install_readback_unverified'


async def verify_installed_candidate(lockdown,proxy_type,candidate,serial,*,require_profile=False):
    """Only read after an acknowledged write. Never reinstall on failed readback."""
    bundle=candidate['bundleID'];last=None
    for delay in (0,.3,.7):
        if delay:await asyncio.sleep(delay)
        try:
            async with proxy_type(lockdown=lockdown) as proxy:
                raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
                raw=await recovery_lookup(proxy,bundle,raw)
            meta=raw.get(bundle,{})
            row=next((r for r in normalize_apps(raw) if r['bundleID']==bundle),None)
            if not row or row['version']!=candidate['version'] or text_value(meta.get('CFBundleVersion'),'Unknown')!=candidate['buildVersion']:
                raise DeviceError('Installed version/build could not be read back.')
            ent=meta.get('Entitlements');ent=ent if isinstance(ent,dict) else {}
            identifier=candidate['signingIdentifier'];team=candidate['signingTeam'];identity=candidate['signingIdentity']
            ids={v for v in (meta.get('ApplicationIdentifier'),meta.get('application-identifier'),ent.get('application-identifier')) if isinstance(v,str) and v}
            teams={v for v in (meta.get('TeamIdentifier'),ent.get('com.apple.developer.team-identifier')) if isinstance(v,str) and v}
            signer=meta.get('SignerIdentity');signer=signer.strip().upper() if isinstance(signer,str) else ''
            if (ids and ids!={identifier}) or (teams and teams!={team}) or (re.fullmatch(r'[0-9A-F]{40}',signer) and signer!=identity):
                raise InstallReadbackUnverified('iOS acknowledged the installation, but readback reports a different signing identity. Do not retry or remove the app; inspect it first.')
            proof=candidate['profileEvidence']
            if require_profile:
                profiles=await read_device_profiles(lockdown)
                found=False
                for profile in matching_device_profiles(bundle,meta,profiles):
                    try:
                        pid,pteam,_,certs=profile_family(profile,bundle,serial)
                        if pid==identifier and pteam==team and identity in certs and profile_date(profile).timestamp()>=proof['expiry'] and (not proof.get('uuid') or profile.get('UUID')==proof['uuid']):
                            found=True;break
                    except (DeviceError,ValueError,TypeError,KeyError):continue
                if not found:raise DeviceError('New profile is not visible in device readback.')
            return
        except InstallReadbackUnverified:raise
        except Exception as exc:last=exc
    raise InstallReadbackUnverified('iOS acknowledged the install/upgrade, but the resulting app or profile could not be verified. No automatic retry. Open the app on iPhone, refresh App Manager and inspect its expiry. '+str(last)) from last


async def sign_ipa(args, serial, *, profile_provider=None, required_team=None, report=True, preferred_identity=None):
    if sys.platform != 'darwin':
        raise DeviceError('IPA signing requires macOS security and codesign tools.')
    source, output = Path(args.path), Path(args.output)
    new_bundle = validate_bundle_id(args.new_bundle)
    if output.suffix.lower() != '.ipa' or output.exists() or output.is_symlink() or output.resolve() == source.resolve() or not output.parent.is_dir():
        raise DeviceError('Choose a new .ipa output filename in an existing folder. The original is never overwritten.')
    with tempfile.TemporaryDirectory(prefix='iphonemirror-sign-') as temporary:
        work = Path(temporary)
        emit('progress', text='Preparing a private copy of the IPA…')
        removed=verify_extension_selection(inspect_ipa(source),getattr(args,'remove_extensions',None))
        app, info = await extract_for_signing(source, work, args.bundle)
        remove_selected_extensions(app,info,removed)
        nested = code_to_sign(app, info)
        if getattr(args,'require_no_embedded',False) and any(p.suffix.casefold() in ('.app','.appex') for p in nested):
            raise DeviceError('Linked IPA renewal requires an app without embedded apps or extensions. Nothing was signed.')
        original = await existing_entitlements(app)
        for path in nested:
            if path.suffix.casefold() not in ('.app', '.appex') and await existing_entitlements(path):
                raise DeviceError('An embedded library or framework has its own entitlements; this signing workflow does not change them.')
        profile_path = Path(await profile_provider(work)) if profile_provider is not None else Path(args.profile)
        if not profile_path.is_file() or profile_path.suffix.lower() != '.mobileprovision' or not 0 < profile_path.stat().st_size <= MAX_PROFILE:
            raise DeviceError('Choose a valid .mobileprovision file from Xcode.')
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
        if required_team is not None and team != required_team:
            raise DeviceError('Apple returned a profile for another development team. No IPA was signed.')
        identities = (await apple_tool(SECURITY, 'find-identity', '-v', '-p', 'codesigning')).decode('utf-8', errors='replace')
        identity = select_signing_identity(identities, certificates, preferred_identity)
        renew_after = getattr(args, 'renew_after', None)
        if renew_after is not None:
            expiry = profile['ExpirationDate']
            expiry = expiry.replace(tzinfo=timezone.utc) if expiry.tzinfo is None else expiry.astimezone(timezone.utc)
            if expiry.timestamp() <= renew_after:
                raise DeviceError('Apple did not return a newer profile. Nothing was installed. Try again closer to expiration.')
            if identity != preferred_identity or identifier != getattr(args, 'renew_identifier', None):
                raise DeviceError('Renewal requires the original signing identity and application identifier. Nothing was installed.')
        recovery_validator=getattr(args,'recovery_validator',None)
        if recovery_validator is not None and not recovery_validator(profile):
            raise DeviceError('Recovery profile does not preserve the verified signing authorization. Nothing was installed.')
        rename_base=getattr(args,'rename_base',None)
        if rename_base is not None and (identity!=preferred_identity or not rename_profile_compatible(profile,rename_base,new_bundle,serial,required_team,preferred_identity,args.rename_identifier)):
            raise DeviceError('Rename: signing profile or certificate changed. Nothing was installed.')
        entitlements, omitted = make_entitlements(original, identifier, team, grants, args.allow_reduced)
        expected_entitlements=getattr(args,'recovery_entitlements',None)
        if expected_entitlements is not None and entitlements!=expected_entitlements:
            raise DeviceError('Recovery would change the installed app entitlements. Nothing was installed.')
        if preferred_identity is not None and identity != preferred_identity:
            # Xcode may choose another valid certificate. Do not silently use an
            # unauthorized key or claim that its Keychain approval was remembered.
            emit('progress', text='The profile requires another signing key. macOS may ask for its access permission.')
        # Obtain and validate every embedded profile before modifying any bundle.
        embedded = {}
        used_ids = {new_bundle}
        for index, path in enumerate(nested):
            if path.suffix.casefold() not in ('.app', '.appex'):
                continue
            child_info = plistlib.loads((path / 'Info.plist').read_bytes())
            old_child = validate_bundle_id(child_info.get('CFBundleIdentifier'))
            if not old_child.startswith(args.bundle + '.'):
                raise DeviceError('Embedded bundle ID is not prefixed by the main app ID: ' + old_child)
            child_id = validate_bundle_id(new_bundle + old_child[len(args.bundle):])
            if child_id in used_ids:
                raise DeviceError('Duplicate embedded bundle identifier: ' + child_id)
            used_ids.add(child_id)
            child_work = work / ('embedded-profile-' + str(index))
            child_work.mkdir()
            def compatible(value):
                try:
                    _, t, _, certs = signing_profile(value, child_id, serial)
                    return t == team and identity in certs
                except DeviceError:
                    return False
            emit('progress', text='Preparing profile for ' + child_id)
            if profile_provider is None:
                child_profile = await matching_cached_profile(child_id, team, serial, preferred=identity, compatible=compatible, newer_than=renew_after)
                if child_profile is None:
                    raise DeviceError('No cached development profile for ' + child_id)
            else:
                child_profile = await get_quick_profile(child_work, child_id, team, serial, preferred=identity, compatible=compatible, newer_than=renew_after)
            child_data = Path(child_profile).read_bytes()
            if not 0 < len(child_data) <= MAX_PROFILE:
                raise DeviceError('Invalid embedded provisioning profile size.')
            child_copy = child_work / 'selected.mobileprovision'
            child_copy.write_bytes(child_data)
            child_value = plistlib.loads(await apple_tool(SECURITY, 'cms', '-D', '-i', child_copy))
            child_identifier, child_team, child_grants, child_certs = signing_profile(child_value, child_id, serial)
            if child_team != team or identity not in child_certs:
                raise DeviceError('Embedded profile does not authorize the main signing identity: ' + child_id)
            if renew_after is not None and profile_date(child_value).timestamp() <= renew_after:
                raise DeviceError('Embedded profile did not extend past the previous app expiry: ' + child_id)
            child_entitlements, child_omitted = make_entitlements(await existing_entitlements(path), child_identifier, team, child_grants, args.allow_reduced)
            omitted.extend(child_omitted)
            child_info['CFBundleIdentifier'] = child_id
            for key in ('WKCompanionAppBundleIdentifier', 'WKAppBundleIdentifier'):
                value = child_info.get(key)
                if isinstance(value, str) and (value == args.bundle or value.startswith(args.bundle + '.')):
                    child_info[key] = new_bundle + value[len(args.bundle):]
            child_entitlements_path = child_work / 'entitlements.plist'
            child_entitlements_path.write_bytes(plistlib.dumps(child_entitlements))
            embedded[path] = (child_info, child_data, child_entitlements_path, child_entitlements)
        await apply_display_name(app,info,getattr(args,'display_name',None))
        version=validated_version(getattr(args,'version_override',None));build=validated_version(getattr(args,'build_override',None))
        apply_version_overrides(info,version,build)
        info['CFBundleIdentifier'] = new_bundle
        (app / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        (app / 'embedded.mobileprovision').write_bytes(profile_data)
        entitlements_path = work / 'entitlements.plist'
        entitlements_path.write_bytes(plistlib.dumps(entitlements))
        emit('progress', text='Signing frameworks and application with Apple Development…')
        for path in nested:
            if path in embedded:
                child_info, child_data, child_entitlements_path, child_entitlements = embedded[path]
                (path / 'Info.plist').write_bytes(plistlib.dumps(child_info, fmt=plistlib.FMT_BINARY))
                (path / 'embedded.mobileprovision').write_bytes(child_data)
                await apple_tool(CODESIGN, '--force', '--sign', identity, '--timestamp=none', '--generate-entitlement-der', '--entitlements', child_entitlements_path, path)
                await apple_tool(CODESIGN, '--verify', '--strict', path)
                if await existing_entitlements(path) != child_entitlements:
                    raise DeviceError('Embedded signed entitlements differ from approved set.')
            else:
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
            if metadata['bundleID'] != new_bundle or not metadata['profile'] or not metadata['resources'] or (version is not None and metadata.get('version')!=version) or (build is not None and metadata.get('buildVersion')!=build):
                raise DeviceError('Signed archive validation failed. No IPA was saved.')
            os.link(staged, output)  # Atomic publication, no overwrite.
        finally:
            staged.unlink(missing_ok=True)
        if report:
            emit('ipa', ipa=metadata)
        else:
            metadata.update(signingIdentity=identity, signingIdentifier=identifier, signingTeam=team,
                            profileEvidence=issued_profile_evidence(profile,entitlements))
            if rename_base is not None:
                metadata['renameProfile']=profile
        emit('progress', text=('Signed copy saved locally.' if report else 'Signed temporary copy verified.') + (' Some unsupported capabilities were removed with your approval.' if omitted else ''))
        return metadata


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


def matching_device_profiles(bundle, metadata, profiles):
    # Identify installed apps, not just matching bundle strings from stale
    # profiles. Keep Store apps and conflicting installation metadata out.
    if not isinstance(metadata, dict) or metadata.get('IsAppStoreVendable') is True or metadata.get('iTunesMetadata'):
        return []
    entitlements = metadata.get('Entitlements')
    entitlements = entitlements if isinstance(entitlements, dict) else {}
    identifiers = {value for value in (
        metadata.get('ApplicationIdentifier'), metadata.get('application-identifier'),
        entitlements.get('application-identifier')) if isinstance(value, str) and value}
    teams = {value for value in (metadata.get('TeamIdentifier'),
             entitlements.get('com.apple.developer.team-identifier')) if isinstance(value, str) and value}
    if len(identifiers)>1 or len(teams)>1:
        return []
    app_id = next(iter(identifiers), None)
    team = next(iter(teams), None)
    if app_id and app_id.partition('.')[2] != bundle:
        return []
    quick = re.fullmatch(r'com\.iphonemirror\.personal\.([a-z0-9]{10})\.a[0-9a-f]{32}', bundle)
    if not app_id and not team and quick:
        team=quick.group(1).upper()
    if not app_id and not team:
        return []
    result=[]
    for profile in profiles:
        if not isinstance(profile,dict):continue
        grants=profile.get('Entitlements')
        if not isinstance(grants,dict):continue
        grant=grants.get('application-identifier')
        if not isinstance(grant,str) or grant.partition('.')[2]!=bundle:continue
        if app_id and app_id!=grant:continue
        if team and grants.get('com.apple.developer.team-identifier')!=team:continue
        result.append(profile)
    return result


def profile_date(profile):
    expiry=profile.get('ExpirationDate')
    if not isinstance(expiry,datetime):
        raise DeviceError('Profile has no valid expiry.')
    return expiry.replace(tzinfo=timezone.utc) if expiry.tzinfo is None else expiry.astimezone(timezone.utc)


def profile_family(profile,bundle,serial):
    # Expired development profiles can identify the existing app. Require an
    # exact App ID, an authorized device, and complete grants/certificates.
    # Never guess which signing certificate was used from its Team ID alone.
    identifier,team,grants,certs=signing_profile(profile,bundle,serial,now=datetime(1,1,1,tzinfo=timezone.utc))
    if grants.get('application-identifier')!=identifier or not TEAM_ID.fullmatch(team):
        raise DeviceError('Profile-only renewal needs an exact development App ID.')
    # Profile-only refresh never rewrites the executable. The certificate
    # fingerprints are an authorization set, not proof of the actual signer.
    return identifier,team,grants,certs


def same_profile_family(left,right,bundle,serial):
    try:
        return profile_family(left,bundle,serial)==profile_family(right,bundle,serial)
    except (DeviceError,ValueError,TypeError,KeyError,OverflowError):
        return False


def required_signer_certificates(profile,metadata=None):
    """Keep all possible existing signers unless the device reports an exact
    certificate fingerprint. A team ID, certificate display name, local key
    or cached IPA manifest alone does not prove the installed binary's signer.
    """
    certificates=profile.get('DeveloperCertificates')
    if not isinstance(certificates,list) or not certificates or not all(isinstance(c,bytes) and c for c in certificates):
        raise DeviceError('Provisioning profile contains no usable signing certificate.')
    fingerprints={hashlib.sha1(c).hexdigest().upper() for c in certificates}
    reported=metadata.get('SignerIdentity') if isinstance(metadata,dict) else None
    if isinstance(reported,str):
        # InstallationProxy may report an identity string, not a fingerprint.
        # Never infer a certificate from a common name, which can be duplicated.
        reported=reported.strip().upper()
        if re.fullmatch(r'(?:[0-9A-F]{40}|[0-9A-F]{64})',reported):
            exact={hashlib.sha1(c).hexdigest().upper() for c in certificates
                   if reported in (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())}
            if len(exact)==1:return exact
    return fingerprints


def profile_preserves_authorization(old,new,bundle,serial,metadata=None):
    """Directional compatibility: same app/team/grants, preserve signers.
    Extra certificates in an Apple-issued profile do not invalidate an app.
    """
    try:
        base=profile_family(old,bundle,serial)
        candidate=profile_family(new,bundle,serial)
        return base[:3]==candidate[:3] and required_signer_certificates(old,metadata)<=candidate[3]
    except (DeviceError,ValueError,TypeError,KeyError,OverflowError):
        return False


def latest_matching_profile(matches,bundle,serial=None,metadata=None):
    if not matches:return None
    try:
        # After an explicitly verified same-Team re-sign, older device
        # profiles can remain. Only an exact live fingerprint distinguishes
        # the new executable from a stale authorization. A name never does.
        reported=metadata.get('SignerIdentity') if isinstance(metadata,dict) else None
        if isinstance(reported,str) and re.fullmatch(r'(?:[0-9A-F]{40}|[0-9A-F]{64})',reported.strip().upper()):
            fingerprint=reported.strip().upper()
            matching=[p for p in matches if any(isinstance(c,bytes) and fingerprint in
                      (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())
                      for c in p.get('DeveloperCertificates',[]))]
            if not matching:return None
            matches=matching
        dates={profile_date(p) for p in matches}
        if serial is None:
            # Legacy callers lack the device needed to validate authorization.
            return max(matches,key=profile_date) if len(dates)==1 else None
        latest=max(dates)
        for candidate in matches:
            if profile_date(candidate)==latest and all(profile_preserves_authorization(p,candidate,bundle,serial,metadata) for p in matches):
                return candidate
        # Never display a newer date from a profile which may exclude the
        # installed signer or change the original authorized capabilities.
        return None
    except (DeviceError,ValueError,TypeError,OverflowError):
        return None


def direct_profile_choice(bundle,metadata,profiles,serial,identities):
    matches=matching_device_profiles(bundle,metadata,profiles)
    old=latest_matching_profile(matches,bundle,serial,metadata)
    if old is None:
        raise DeviceError('No unambiguous compatible development profile on this iPhone.')
    identifier,team,grants,certs=profile_family(old,bundle,serial)
    if not isinstance(old.get('UUID'),str) or not re.fullmatch(r'[0-9a-fA-F-]{36}',old['UUID']):
        raise DeviceError('The installed profile has no usable UUID.')
    # We only know the main app profile; don't silently leave known extensions
    # with expired profiles. The original IPA path has its own checks.
    if any(metadata.get(key) for key in ('PlugIns','AppExtensionUUIDs','AppExtensions')):
        raise DeviceError('Profile-only renewal of app extensions is not supported.')
    for p in profiles:
        grant=p.get('Entitlements',{}).get('application-identifier') if isinstance(p,dict) and isinstance(p.get('Entitlements'),dict) else None
        if isinstance(grant,str) and grant.startswith(identifier+'.'):
            raise DeviceError('Related extension profiles require a separate signing workflow.')
    # InstallationProxy metadata is not an authoritative code-signature audit.
    # It can contain entitlements that do not need a provisioning-profile grant
    # or values (including wildcard groups) that the new-signature validator
    # deliberately rejects. This operation never re-signs the executable:
    # matching_device_profiles checks its reported App ID/team, and
    # validate_profile_replacement requires the exact existing profile grants
    # and required signing certificates, for this device, before any write.
    # Do not use the fresh-IPA entitlement builder to gate a profile refresh.
    identity=select_signing_identity(identities,required_signer_certificates(old,metadata))
    return old,team,identity


def phone_refresh_supported(bundle,profile,serial):
    """Only offer the iPhone handoff for a current LiveContainer development profile.
    A bundle name cannot tell us whether the user installed the SideStore edition.
    """
    if not re.fullmatch(r'com\.kdt\.livecontainer(?:\.[A-Za-z0-9]{10})?',bundle):
        return False
    try:
        identifier,team,grants,_=signing_profile(profile,bundle,serial)
        return (identifier==grants.get('application-identifier') and
                (bundle=='com.kdt.livecontainer' or bundle.rsplit('.',1)[1].upper()==team))
    except DeviceError:
        return False


def annotate_profile_expiry(rows, raw, profiles, serial=None, identities=None):
    """Display the newest equivalent device authorization, not launch validity."""
    for row in rows:
        for field in ('profileExpiry','profileRenewable','renewalMethod','renewalReason'):
            row.pop(field,None)
        bundle=row['bundleID'];metadata=raw.get(bundle,{})
        matches=matching_device_profiles(bundle,metadata,profiles)
        old=latest_matching_profile(matches,bundle,serial,metadata)
        if old is None:continue
        row['profileExpiry']=profile_date(old).timestamp()
        if serial is not None and identities is not None:
            try:
                direct_profile_choice(bundle,metadata,profiles,serial,identities)
                row.update(profileRenewable=True,renewable=True,renewalMethod='profile',
                           renewalReason='Refresh the existing development profile without reinstalling the app.')
            except DeviceError as exc:
                row['renewalReason']=str(exc)
                if phone_refresh_supported(bundle,old,serial):
                    # This is interactive only. Never opt it into the Mac's
                    # batch/automatic renewal or change cached IPA eligibility.
                    row.update(renewalMethod='iphone',renewalReason=
                               'Refresh through built-in SideStore on the unlocked iPhone. Mac renewal: '+str(exc))
    return rows


async def local_renewal_identities(*,strict=False):
    if sys.platform!='darwin':return ''
    try:
        return (await apple_tool(SECURITY,'find-identity','-v','-p','codesigning',timeout=10)).decode('utf-8',errors='replace')
    except (DeviceError,OSError,TimeoutError) as exc:
        if strict:
            raise DeviceError('Keychain could not be checked. Unlock the login keychain and run Smart Renew again.') from exc
        return ''


async def read_device_profiles(lockdown,blobs=None):
    from pymobiledevice3.services.misagent import MisagentService
    async def read():
        async with MisagentService(lockdown) as service:
            profiles=await service.copy_all()
            if blobs is not None:
                # Pinned pymobiledevice3 ProvisioningProfile.buf is the original
                # CMS document, not a reserialized plist. Keep it in memory only.
                ambiguous=set()
                for item in profiles:
                    uid=item.plist.get('UUID') if isinstance(item.plist,dict) else None
                    data=getattr(item,'buf',None)
                    if isinstance(uid,str) and isinstance(data,bytes) and 0<len(data)<=MAX_PROFILE:
                        if uid in blobs and blobs[uid]!=data:ambiguous.add(uid)
                        blobs[uid]=data
                for uid in ambiguous:blobs.pop(uid,None)
            return [profile.plist for profile in profiles]
    return await asyncio.wait_for(read(),10)


async def device_icons(lockdown, rows):
    # Icons are optional and bounded: unavailable services leave the generic icon.
    async def read():
        from pymobiledevice3.services.springboard import SpringBoardServicesService
        async with SpringBoardServicesService(lockdown) as service:
            total = 0
            ordered = sorted(rows, key=lambda r: ('profileExpiry' not in r, r['name'].casefold()))
            for row in ordered[:32]:
                try:
                    data = await asyncio.wait_for(service.get_icon_pngdata(row['bundleID']), 0.8)
                    if isinstance(data, bytes) and 24 <= len(data) <= 131072 and data.startswith(b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR') and all(0 < d <= 512 for d in struct.unpack('>II', data[16:24])) and total+len(data) <= 1024**2:
                        row['iconPNG'] = base64.b64encode(data).decode('ascii')
                        total += len(data)
                except Exception:
                    continue
    try:
        await asyncio.wait_for(read(), 8)
    except Exception:
        pass
    return rows


async def device_profile_expiry(lockdown, rows, raw, serial=None):
    if not rows:return rows
    try:
        profiles=await read_device_profiles(lockdown)
        identities=await local_renewal_identities() if serial is not None else None
        return annotate_profile_expiry(rows,raw,profiles,serial,identities)
    except Exception:
        # Older or restricted iOS versions may refuse profile enumeration.
        return rows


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
    charging = await optional_value(lockdown, 'com.apple.mobile.battery', 'BatteryIsCharging')
    total = await optional_value(lockdown, 'com.apple.disk_usage', 'TotalDataCapacity')
    free = await optional_value(lockdown, 'com.apple.disk_usage', 'TotalDataAvailable')
    return dict(id=serial, name=text_value(values.get('DeviceName'), 'iPhone'),
                model=text_value(values.get('ProductType'), 'Unknown model'),
                ios=text_value(values.get('ProductVersion'), 'Unknown iOS'),
                developerMode=developer if type(developer) is bool else None,
                battery=battery if type(battery) is int and 0 <= battery <= 100 else None,
                charging=charging if type(charging) is bool else None,
                total=total if type(total) is int and total >= 0 else None,
                free=free if type(free) is int and free >= 0 else None)


async def verified_install(lockdown, path, candidate, developer, serial, list_devices, progress, *, before_install=None, upgrade=False):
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
            if before_install is not None:
                await before_install()
            emit('progress', text='USB verified · iOS checking signature and installing…', percent=90)
            options = {'PackageType': 'Developer'} if developer else {}
            try:
                async with InstallationProxyService(lockdown=lockdown) as proxy:
                    await asyncio.wait_for(proxy.send_package('Upgrade' if upgrade else 'Install', options, progress, remote),900)
            except (TimeoutError,ConnectionError) as exc:
                raise InstallReadbackUnverified('The verified IPA was sent to iOS, but installation acknowledgement was interrupted. Its outcome is unknown. Reconnect and refresh; do not automatically retry.') from exc
            except Exception as exc:
                raise DeviceError('USB transfer verified: staged IPA matches the original (SHA-256).\n\n'
                                  + describe_error(exc, 'install')) from exc
        finally:
            # Keep the original verification/installation error even if cleanup fails.
            with contextlib.suppress(Exception):
                await afc.rm_single(remote, force=True)


def library_root():
    return Path.home() / 'Library/Application Support/iPhoneMirror Unified/IPA Library'


def library_folder(serial, bundle):
    key = hashlib.sha256((serial + '\0' + validate_bundle_id(bundle)).encode('utf-8')).hexdigest()
    return library_root() / key


def file_digest(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for chunk in iter(lambda: stream.read(TRANSFER_CHUNK), b''):
            digest.update(chunk)
    return digest.hexdigest()


UPDATE_PENDING = 'update.pending.json'


def has_pending_update(serial,bundle):
    return os.path.lexists(library_folder(serial,bundle)/UPDATE_PENDING)


def library_entry(serial, bundle, *, include_pending=False):
    folder = library_folder(serial, bundle)
    try:
        manifest = folder / 'entry.json'
        if folder.is_symlink() or manifest.is_symlink() or manifest.stat().st_size > 16384:
            return None
        if not include_pending and has_pending_update(serial,bundle):
            return None
        record = json.loads(manifest.read_text(encoding='utf-8'))
        return validate_library_record(record,folder,bundle)
    except (OSError, ValueError, TypeError, KeyError, DeviceError):
        return None


def validate_library_record(record,folder,bundle):
    try:
        if not isinstance(record, dict) or record.get('bundle') != bundle:
            return None
        original, team = record['original'], record['team']
        if record.get('displayName') is not None and validated_display_name(record['displayName']) != record['displayName']:
            return None
        if quick_target_bundle(original,team,record.get('clone'),record.get('customBundle')) != bundle:
            return None
        for key in ('versionOverride','buildOverride'):
            if key in record:validated_version(record[key])
        if record.get('versionOverride') is not None and record['version']!=record['versionOverride']:
            return None
        if not isinstance(record['identity'], str) or not re.fullmatch(r'[0-9A-F]{40}', record['identity']):
            return None
        identifier = record['identifier']
        if not isinstance(identifier, str) or identifier.partition('.')[2] != bundle:
            return None
        digest = record['sha256']
        if not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{64}', digest):
            return None
        filename = record['file']
        if not isinstance(filename, str) or not re.fullmatch(r'[0-9a-f]{32}\.ipa', filename):
            return None
        path = folder / filename
        if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= MAX_IPA:
            return None
        validated_removed_extensions(record.get('removedExtensions'))
        if not isinstance(record['version'], str) or type(record['allowReduced']) is not bool:
            return None
        return record, path
    except (OSError, ValueError, TypeError, KeyError, DeviceError):
        return None


async def copy_library_source(source, destination):
    digest = hashlib.sha256()
    total = 0
    with Path(source).open('rb') as src, destination.open('xb') as dst:
        os.chmod(destination, 0o600)
        while True:
            chunk = src.read(TRANSFER_CHUNK)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_IPA:
                raise DeviceError('IPA library input exceeds the size limit.')
            dst.write(chunk)
            digest.update(chunk)
            await asyncio.sleep(0)
    return digest.hexdigest()


async def install_and_remember(args, serial, list_devices, connect, progress):
    target = quick_requested_bundle(args)
    if has_pending_update(serial,target):
        raise DeviceError('A previous update has an unverified result. Refresh App Manager to reconcile it before changing this app.')
    version=validated_version(getattr(args,'version_override',None))
    build=validated_version(getattr(args,'build_override',None))
    removed=verify_extension_selection(inspect_ipa(args.path),getattr(args,'remove_extensions',None))
    if not getattr(args, 'remember', False):
        signed = await quick_install(args, serial, list_devices, connect, progress)
        # A successful non-archived replacement must not leave an old record
        # eligible to reinstall different bytes with the same version.
        folder = library_folder(serial, target)
        previous = library_entry(serial, target)
        if previous:
            (folder / 'entry.json').unlink()
            with contextlib.suppress(OSError):
                previous[1].unlink()
        return signed
    folder = library_folder(serial, target)
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.is_symlink() or library_root().is_symlink():
        raise DeviceError('IPA library folder must not be a symbolic link.')
    previous = library_entry(serial, target)
    filename = uuid.uuid4().hex + '.ipa'
    archive = folder / filename
    manifest = folder / 'entry.json'
    temp_manifest = folder / (uuid.uuid4().hex + '.json.tmp')
    committed = False
    retain_unverified = False
    try:
        emit('progress', text='Saving a private original IPA for future renewal…')
        digest = await copy_library_source(args.path, archive)
        metadata = inspect_ipa(archive)
        if metadata['bundleID'] != args.bundle:
            raise DeviceError('IPA changed while copying. Nothing was installed.')
        local_args = argparse.Namespace(**vars(args))
        local_args.path = str(archive)
        if getattr(args,'require_existing',False) and digest!=args.expected_digest:
            raise DeviceError('Saved IPA changed during preparation. Nothing was installed.')
        try:
            signed = await quick_install(local_args, serial, list_devices, connect, progress)
        except InstallReadbackUnverified:
            retain_unverified=True
            emit('progress',text='Install outcome uncertain; retaining original archive for manual recovery.')
            raise
        # Publish only after a successful device installation, with the actual
        # selected certificate and application identifier (not the UI preference).
        record = dict(bundle=target, original=args.bundle, team=args.team,
                      identity=signed['signingIdentity'], identifier=signed['signingIdentifier'],
                      sha256=digest, file=filename, version=version or metadata['version'],
                      name=metadata['name'], allowReduced=bool(args.allow_reduced),
                      installedAt=datetime.now(timezone.utc).isoformat())
        if removed:record['removedExtensions']=removed
        if isinstance(signed.get('profileEvidence'),dict):record['lastIssuedProfile']=signed['profileEvidence']
        if getattr(args,'clone',None) is not None:
            record['clone'] = args.clone
        display=validated_display_name(getattr(args,'display_name',None))
        if display is not None:record['displayName']=display
        if getattr(args,'new_bundle',None) is not None:record['customBundle']=args.new_bundle
        if version is not None:record['versionOverride']=version
        if build is not None:record['buildOverride']=build
        try:
            with temp_manifest.open('x', encoding='utf-8') as stream:
                os.chmod(temp_manifest, 0o600)
                json.dump(record, stream, ensure_ascii=True)
                stream.flush();os.fsync(stream.fileno())
            os.replace(temp_manifest, manifest)
            committed = True
        except OSError as exc:
            raise DeviceError('The IPA was installed, but the local renewal record could not be saved. Refresh before retrying: ' + str(exc)) from exc
        if previous and previous[1] != archive:
            with contextlib.suppress(OSError):
                previous[1].unlink()
        return signed
    finally:
        temp_manifest.unlink(missing_ok=True)
        if not committed and not retain_unverified:
            archive.unlink(missing_ok=True)


def remember_profile_evidence(serial,bundle,evidence):
    if not isinstance(evidence,dict):return
    saved=library_entry(serial,bundle)
    if not saved:return
    record,archive=saved;folder=archive.parent
    staged=folder/(uuid.uuid4().hex+'.json.tmp')
    try:
        updated=dict(record,lastIssuedProfile=evidence,lastRenewalAt=datetime.now(timezone.utc).isoformat())
        write_private_json(staged,updated)
        if library_entry(serial,bundle)==saved:os.replace(staged,folder/'entry.json')
    except (DeviceError,OSError,ValueError,TypeError):
        emit('progress',text='Profile was verified, but local signing history could not be saved.')
    finally:
        with contextlib.suppress(OSError):staged.unlink(missing_ok=True)


def annotate_library(rows, serial, raw=None):
    for row in rows:
        bundle=row['bundleID']
        pending=has_pending_update(serial,bundle)
        saved = library_entry(serial,bundle,include_pending=True) if pending else library_entry(serial,bundle)
        if saved:
            row['updateOriginal']=saved[0]['original']
            if raw is not None:
                row['updateBuild']=text_value(raw.get(bundle,{}).get('CFBundleVersion'),'Unknown')
            row['updatePending']=pending
            row['updateReady']=not pending and saved[0]['version']==row['version'] and 'profileExpiry' in row and row.get('updateBuild','Unknown')!='Unknown'
        if pending:
            row['updatePending']=True
            # Direct profile refresh can remain available; never reinstall an
            # old archive while an interrupted installation is ambiguous.
            row['renewalReason']='Previous update not yet verified. Refresh; if still pending, right-click this app and choose Review Interrupted Update. Cached IPA actions are paused.'
            continue
        if saved and saved[0]['version'] == row['version']:
            row['librarySaved'] = True
            if not row.get('profileRenewable'):
                row['renewable'] = 'profileExpiry' in row
                if row['renewable']:
                    row.update(renewalMethod='ipa',renewalReason='Re-sign and reinstall the matching saved IPA if a newer profile is available.')
                elif raw is not None and not raw.get(bundle,{}).get('IsAppStoreVendable') and not raw.get(bundle,{}).get('iTunesMetadata') and row.get('updateBuild','Unknown')!='Unknown':
                    row.update(renewalMethod='recover',renewalReason='Expiry unknown · Renew manually to verify the saved IPA and original signing identity before requesting a valid profile.')
                    evidence=saved[0].get('lastIssuedProfile')
                    if isinstance(evidence,dict) and type(evidence.get('expiry')) in (float,int) and 0<evidence['expiry']<253402300800:
                        row['renewalReason']+=' Last locally issued profile: '+datetime.fromtimestamp(evidence['expiry'],timezone.utc).strftime('%Y-%m-%d %H:%M UTC')+' (not verified on iPhone).'
        if not saved and not pending and 'profileExpiry' in row:
            row['canLinkIPA']=True
            linked=linked_ipa_entry(serial,bundle)
            if linked:
                record,_=linked
                row['externalLinked']=True
                build=text_value((raw or {}).get(bundle,{}).get('CFBundleVersion'),'Unknown')
                row['linkedRenewal']=record['version']==row['version'] and record.get('linkedBuild')==build
                if not row.get('profileRenewable'):
                    reason=row.get('renewalReason','Original signing identity is not available.')
                    row['renewalReason']=('Linked IPA · manually check the original Apple Team and re-sign. '+reason
                                          if row['linkedRenewal'] else 'Linked IPA version/build differs. Link the current version first.')
    return rows


def validate_profile_replacement(old,new,bundle,serial,metadata=None):
    # Validate the Apple-issued replacement for this phone again, not just
    # a profile name, team or newer date. Preserve the app's authorized
    # signing certificate(s); additional profile certificates are harmless.
    signing_profile(new,bundle,serial)
    old_id,old_team,old_grants,old_certs=profile_family(old,bundle,serial)
    new_id,new_team,new_grants,new_certs=profile_family(new,bundle,serial)
    if (old_id,old_team)!=(new_id,new_team):
        raise DeviceError('New profile changes the original App ID or development team.')
    required=required_signer_certificates(old,metadata)
    missing=required-new_certs
    if missing:
        if required.isdisjoint(new_certs):
            raise DeviceError('The new Apple profile does not authorize the original signing certificate(s). Profile-only Renew cannot re-sign the installed executable. The original certificate must be included, or a verified saved IPA must be signed and installed using a compatible identity. No app was changed.')
        raise DeviceError(f'The new profile is missing {len(missing)} of {len(required)} possible original signing certificates. The installed signer cannot be identified from the available device metadata. Renew requires all possible signers to remain authorized, or an exact device-reported certificate fingerprint. No app was changed.')
    if old_grants!=new_grants:
        raise DeviceError('New profile changes the original authorized capabilities. No profile was installed.')
    if profile_date(new)<=profile_date(old):
        raise DeviceError('Apple has not issued a newer profile yet. Try again closer to expiration.')
    if not isinstance(new.get('UUID'),str) or not re.fullmatch(r'[0-9a-fA-F-]{36}',new['UUID']) or new['UUID']==old.get('UUID'):
        raise DeviceError('Replacement profile has no distinct valid UUID.')


async def prepare_profile_refresh(old,team,identity,bundle,serial,repair=False,metadata=None):
    def compatible(candidate):
        try:
            validate_profile_replacement(old,candidate,bundle,serial,metadata)
            return True
        except (DeviceError,ValueError,TypeError,KeyError):
            return False
    with tempfile.TemporaryDirectory(prefix='iphonemirror-profile-') as directory:
        work=Path(directory)
        path=Path(await get_quick_profile(work,bundle,team,serial,preferred=identity,
                                          newer_than=profile_date(old).timestamp(),compatible=compatible,repair=repair,renewal_base=old))
        if not path.is_file() or not 0<path.stat().st_size<=MAX_PROFILE:
            raise DeviceError('Xcode did not return a usable profile.')
        with path.open('rb') as stream:
            data=stream.read(MAX_PROFILE+1)
        if not 0<len(data)<=MAX_PROFILE:
            raise DeviceError('Replacement profile exceeds size limit.')
        copy=work/'renewal.mobileprovision';copy.write_bytes(data)
        new=plistlib.loads(await apple_tool(SECURITY,'cms','-D','-i',copy))
        if profile_preserves_authorization(old,new,bundle,serial,metadata) and profile_date(new)<=profile_date(old):
            # This classification is strictly PRE-WRITE. No renewal actually
            # happened. Do not classify a failed device readback as unchanged.
            expiry=profile_date(old)
            state='still valid' if expiry>datetime.now(timezone.utc) else 'expired'
            raise ProfileNotExtended('Xcode returned the existing or an older profile after requesting a fresh one. The installed profile is '+state+'; expiry remains '+expiry.strftime('%Y-%m-%d %H:%M UTC')+'. Apple must issue a newer compatible profile. No app or device profile was changed.')
        validate_profile_replacement(old,new,bundle,serial,metadata)
        return data,new


RECOVERY_SIGNING_FIELDS = ('ApplicationIdentifier','application-identifier','TeamIdentifier','Entitlements',
                           'SignerIdentity','IsAppStoreVendable','iTunesMetadata','PlugIns','AppExtensionUUIDs','AppExtensions')
RECOVERY_LOOKUP_FIELDS = ('CFBundleIdentifier','CFBundleShortVersionString','CFBundleVersion','CFBundleDisplayName',
                          'CFBundleName',*RECOVERY_SIGNING_FIELDS)


async def recovery_lookup(proxy,bundle,raw):
    """Ask for signing attributes explicitly; never replace conflicting live data."""
    if bundle not in raw or not isinstance(raw[bundle],dict) or not callable(getattr(proxy,'lookup',None)):
        return raw
    try:
        result=await asyncio.wait_for(proxy.lookup({'ApplicationType':'User','BundleIDs':[bundle],
                                                   'ReturnAttributes':list(RECOVERY_LOOKUP_FIELDS)}),10)
    except Exception:
        return raw
    if not isinstance(result,dict) or not isinstance(result.get(bundle),dict):
        return raw
    fresh=result[bundle]
    if fresh.get('CFBundleIdentifier') not in (None,bundle):
        raise DeviceError('Installed app identifier changed during lookup. Nothing was installed.')
    merged=dict(raw[bundle])
    for key in RECOVERY_LOOKUP_FIELDS:
        if key not in fresh or fresh[key] is None:continue
        old=merged.get(key)
        if old not in (None,'',{}) and old!=fresh[key]:
            raise DeviceError('Installed app metadata changed during lookup: '+key+'. Refresh before renewing.')
        merged[key]=fresh[key]
    return dict(raw,**{bundle:merged})


async def read_renewal_target(serial,bundle,list_devices,connect,proxy_type,*,profile_blobs=None,allow_unknown=False,enrich=False):
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:raise DeviceError('Device identity changed. Refresh App Manager.')
        if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
            raise DeviceError('Enable Developer Mode before renewing.')
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await proxy.get_apps(application_type='User')
            if enrich:raw=await recovery_lookup(proxy,bundle,raw)
        try:
            profiles=await read_device_profiles(lockdown) if profile_blobs is None else await read_device_profiles(lockdown,profile_blobs)
        except Exception:
            if not allow_unknown:raise
            profiles=[]
        rows=annotate_profile_expiry(normalize_apps(raw),raw,profiles,serial)
        row=next((r for r in rows if r['bundleID']==bundle),None)
        if allow_unknown and not enrich and row is not None and 'profileExpiry' not in row:
            # Only the manual recovery branch uses enriched metadata. Leave
            # known-expiry and profile-only renewal behavior unchanged.
            async with proxy_type(lockdown=lockdown) as proxy:
                raw=await recovery_lookup(proxy,bundle,raw)
            row=next((r for r in normalize_apps(raw) if r['bundleID']==bundle),None)
    if row is None or ('profileExpiry' not in row and not allow_unknown):
        raise RenewalTargetUnavailable('Installed app or matching development profile could not be verified. Refresh App Manager.')
    return row,raw[bundle],profiles


async def install_profile_refresh(serial,bundle,version,old,data,new,list_devices,connect,proxy_type,*,expected_build=None):
    from pymobiledevice3.services.misagent import MisagentService
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    # Re-open USB after Xcode provisioning; verify exact app and profile
    # family immediately before writing any profile to the trusted phone.
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:raise DeviceError('Device identity changed.')
        if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
            raise DeviceError('Developer Mode is no longer enabled.')
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await proxy.get_apps(application_type='User')
            if expected_build:raw=await recovery_lookup(proxy,bundle,raw)
        row=next((r for r in normalize_apps(raw) if r['bundleID']==bundle),None)
        profiles=await read_device_profiles(lockdown)
        if row is None or row['version']!=version or (expected_build and text_value(raw[bundle].get('CFBundleVersion'),'Unknown')!=expected_build):
            raise DeviceError('Installed app version or build changed. Nothing was renewed.')
        current,_,_=direct_profile_choice(bundle,raw[bundle],profiles,serial,await local_renewal_identities())
        if not same_profile_family(old,current,bundle,serial) or profile_date(current)!=profile_date(old) or old.get('UUID')!=current.get('UUID'):
            raise DeviceError('Installed profile changed during provisioning. Refresh before renewing.')
        # Re-evaluate the device's current signer evidence before any write.
        # Never rely solely on the metadata from the earlier Xcode request.
        validate_profile_replacement(current,new,bundle,serial,raw[bundle])
        choose_usb(await asyncio.wait_for(list_devices(),5),serial)
        emit('progress',text='Installing only the new provisioning profile over USB…')
        # From this point on there is NO automatic reinstall/fallback: an
        # interrupted ACK may mean the profile was already installed.
        async with MisagentService(lockdown) as service:
            await asyncio.wait_for(service.install(io.BytesIO(data)),30)
        readback=await read_device_profiles(lockdown)
        installed=next((p for p in readback if isinstance(p,dict) and p.get('UUID')==new['UUID']),None)
        if installed is None:
            raise DeviceError('iOS accepted the profile but its readback could not be verified. Refresh before trying again.')
        validate_profile_replacement(old,installed,bundle,serial,raw[bundle])
        if not same_profile_family(new,installed,bundle,serial) or profile_date(installed)!=profile_date(new):
            raise DeviceError('Replacement profile differs on the device. Refresh before retrying.')
        # Old profiles are deliberately not removed. Matching equivalent
        # profiles display the latest authorization; actual launch is iOS's decision.
        emit('progress',text='New profile verified on iPhone · app was not reinstalled.')



def unknown_renewal_evidence(bundle, metadata, profiles, serial, record, local_signer=None):
    """Recover only a managed install with corroborating live signing evidence."""
    if not isinstance(metadata,dict) or metadata.get('IsAppStoreVendable') is True or metadata.get('iTunesMetadata'):
        raise DeviceError('Unknown expiry recovery requires a managed development app, not an App Store app.')
    identifier,team,identity=record['identifier'],record['team'],record['identity']
    ent=metadata.get('Entitlements')
    ent=ent if isinstance(ent,dict) else {}
    ids={v for v in (metadata.get('ApplicationIdentifier'),metadata.get('application-identifier'),
                     ent.get('application-identifier')) if isinstance(v,str) and v}
    teams={v for v in (metadata.get('TeamIdentifier'),ent.get('com.apple.developer.team-identifier')) if isinstance(v,str) and v}
    if (ids and ids!={identifier}) or (teams and teams!={team}):
        raise DeviceError('Unknown expiry: installed application identifier or Apple Team differs from the saved installation.')
    if any(metadata.get(key) for key in ('PlugIns','AppExtensionUUIDs','AppExtensions')):
        raise DeviceError('Unknown expiry recovery of app extensions is not supported.')
    reported=metadata.get('SignerIdentity')
    reported=reported.strip().upper() if isinstance(reported,str) else ''
    exact=bool(re.fullmatch(r'(?:[0-9A-F]{40}|[0-9A-F]{64})',reported))
    if exact and len(reported)==40 and reported!=identity:
        raise DeviceError('Unknown expiry: iPhone reports a different signing certificate.')
    matches=matching_device_profiles(bundle,metadata,profiles)
    eligible=[]
    for p in matches:
        pid,pteam,grants,certs=profile_family(p,bundle,serial)
        if pid!=identifier or pteam!=team:
            raise DeviceError('Unknown expiry: conflicting installed application identifier or Apple Team.')
        if exact:
            # A device-reported fingerprint can distinguish stale profiles
            # that cannot authorize the actual installed executable.
            if not any(hashlib.sha1(c).hexdigest().upper()==identity and
                       reported in (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())
                       for c in p['DeveloperCertificates']):
                continue
        elif identity not in certs:
            raise DeviceError('Unknown expiry: different or ambiguous signing identity in device profiles.')
        eligible.append(p)
    if not eligible:
        # No device profile: iOS can report a certificate's display name rather
        # than its fingerprint. A name is not proof of the certificate. For an
        # explicitly confirmed manual upgrade, require the saved original key,
        # exact live App ID/team and full reported entitlements as corroboration.
        # Never accept a conflicting fingerprint or a different signer name.
        if matches:
            raise DeviceError('Unknown expiry: device profiles do not authorize the reported original signer. Nothing was installed.')
        if ids!={identifier} or teams!={team} or ent.get('application-identifier')!=identifier or ent.get('com.apple.developer.team-identifier')!=team:
            raise DeviceError('Unknown expiry: iPhone did not expose matching application identifier, Apple Team and entitlements. Nothing was installed.')
        if reported!=identity:
            key_ok=isinstance(local_signer,dict) and local_signer.get('id')==team and local_signer.get('identity')==identity
            label=local_signer.get('name','').strip().upper() if key_ok else ''
            named=bool(label and reported==label and re.match(r'^(APPLE DEVELOPMENT|IPHONE DEVELOPER):',label))
            generic=reported in ('','APPLE DEVELOPMENT','IPHONE DEVELOPER') and ent.get('get-task-allow') is True
            if exact or not key_ok or not (named or generic):
                raise DeviceError('Unknown expiry: iPhone signer cannot be corroborated by the original saved development key and live entitlements. Nothing was installed.')
        return None,None,ent
    grants=eligible[0]['Entitlements']
    if any(p['Entitlements']!=grants for p in eligible):
        raise DeviceError('Unknown expiry: matching profiles authorize different capabilities. Nothing was installed.')
    return grants,max(profile_date(p).timestamp() for p in eligible),None


async def recover_unknown_renewal(bundle,row,metadata,profiles,serial,list_devices,connect,proxy_type,progress,repair=False,reviewed=None):
    saved=library_entry(serial,bundle)
    if reviewed is not None and reviewed!=saved:
        raise DeviceError('The reviewed archive changed. Run Smart Renew again.')
    if not saved:
        raise DeviceError('Unknown expiry: a matching saved original IPA is required. No app was changed.')
    record,archive=saved
    build=text_value(metadata.get('CFBundleVersion'),'Unknown')
    if row['version']!=record['version'] or build=='Unknown' or record_build(record,archive)!=build:
        raise DeviceError('Unknown expiry: installed version/build does not match the saved IPA. Nothing was installed.')
    identity=record['identity'];team=record['team'];identifier=record['identifier']
    local_signer=next((r for r in await signing_teams(identity) if r['id']==team and r['identity']==identity),None)
    if local_signer is None:
        raise DeviceError('Unknown expiry: the original Apple Development private key is unavailable in Keychain.')
    evidence=unknown_renewal_evidence(bundle,metadata,profiles,serial,record,local_signer)
    grants,old_expiry,expected_entitlements=evidence
    cutoff=max(datetime.now(timezone.utc).timestamp(),old_expiry or 0)
    def compatible(profile):
        try:
            pid,pteam,pg,certs=profile_family(profile,bundle,serial)
            return (pid==identifier and pteam==team and identity in certs
                    and profile_date(profile).timestamp()>cutoff
                    and (grants is None or pg==grants)
                    and (expected_entitlements is None or all(k in pg and entitlement_allowed(v,pg[k]) for k,v in expected_entitlements.items())))
        except (DeviceError,ValueError,TypeError,KeyError,OverflowError):
            return False
    name=validated_display_name(row['name'])
    with tempfile.TemporaryDirectory(prefix='iphonemirror-recover-renew-') as directory:
        work=Path(directory)
        snapshot=work/'original.ipa';signed=work/'signed.ipa'
        emit('progress',text='Unknown expiry · verifying the original saved IPA and signing identity…')
        if await copy_library_source(archive,snapshot)!=record['sha256'] or record_build(record,snapshot)!=build:
            raise DeviceError('Saved IPA integrity or build changed. Nothing was installed.')
        async def provide_profile(sign_work):
            choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            return await get_quick_profile(sign_work,bundle,team,serial,preferred=identity,
                                           newer_than=cutoff,compatible=compatible,repair=repair)
        signing=argparse.Namespace(path=str(snapshot),output=str(signed),profile=None,bundle=record['original'],
            new_bundle=bundle,allow_reduced=record['allowReduced'],display_name=name,
            version_override=record.get('versionOverride'),build_override=record.get('buildOverride'),
            renew_after=cutoff,renew_identifier=identifier,recovery_validator=compatible,
            recovery_entitlements=expected_entitlements,remove_extensions=record.get('removedExtensions'))
        candidate=await sign_ipa(signing,serial,profile_provider=provide_profile,required_team=team,
                                 report=False,preferred_identity=identity)
        if (not candidate or candidate.get('bundleID')!=bundle or candidate.get('version')!=row['version']
                or candidate.get('buildVersion')!=build or candidate.get('name')!=name
                or not candidate.get('profile') or not candidate.get('resources')
                or candidate.get('signingIdentity')!=identity or candidate.get('signingIdentifier')!=identifier):
            raise DeviceError('Recovery signing did not preserve the original app identity, version or build. Nothing was installed.')
        choose_usb(await asyncio.wait_for(list_devices(),5),serial)
        async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
            if lockdown.udid!=serial:
                raise DeviceError('Device identity changed. Nothing was installed.')
            if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
                raise DeviceError('Enable Developer Mode before renewing.')
            async def confirm_before_install():
                if library_entry(serial,bundle)!=(record,archive):
                    raise DeviceError('Saved installation changed. Nothing was installed.')
                async with proxy_type(lockdown=lockdown) as proxy:
                    raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
                    raw=await recovery_lookup(proxy,bundle,raw)
                current=raw.get(bundle,{})
                current_row=next((r for r in normalize_apps(raw) if r['bundleID']==bundle),None)
                if not current_row or current_row['version']!=row['version'] or current_row['name']!=row['name'] or text_value(current.get('CFBundleVersion'),'Unknown')!=build:
                    raise DeviceError('Installed app, name, version or build changed. Nothing was installed.')
                try:
                    current_profiles=await read_device_profiles(lockdown)
                except Exception:
                    current_profiles=[]
                if (any(current.get(k)!=metadata.get(k) for k in RECOVERY_SIGNING_FIELDS)
                        or unknown_renewal_evidence(bundle,current,current_profiles,serial,record,local_signer)!=evidence):
                    raise DeviceError('Installed signing evidence changed during preparation. Refresh before renewing.')
                choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            await confirm_before_install()
            emit('progress',text='Original app and key checked · requesting iOS Upgrade without uninstalling…')
            await verified_install(lockdown,signed,candidate,True,serial,list_devices,progress,before_install=confirm_before_install,upgrade=True)
            await verify_installed_candidate(lockdown,proxy_type,candidate,serial,require_profile=True)
        remember_profile_evidence(serial,bundle,candidate.get('profileEvidence'))
        emit('progress',text='Renewed profile verified on iPhone · launch the app to confirm.')
    proof=candidate.get('profileEvidence')
    return proof.get('expiry') if isinstance(proof,dict) else None


AUTO_RENEW_HOURS = (24, 48, 72)


def auto_renew_due(expiry, hours=24, now=None):
    """Match the native scheduling window; reject invalid input before provisioning."""
    if type(hours) is not int or hours not in AUTO_RENEW_HOURS:
        return False
    if type(expiry) not in (int, float) or not math.isfinite(expiry) or abs(expiry) >= 253402300800:
        return False
    now = datetime.now(timezone.utc).timestamp() if now is None else now
    return expiry <= now + hours * 3600


def emit_renewal_readback(bundle, previous, renewed):
    # Only call after the existing verified profile/installation readback.
    # Missing or malformed metadata must not be turned into a success record.
    def valid(value):
        return type(value) in (int, float) and math.isfinite(value) and 0 < value < 253402300800
    if not valid(renewed) or (previous is not None and (not valid(previous) or renewed <= previous)):
        return
    emit('renewal-readback', installedBundle=bundle, previousExpiry=previous, renewedExpiry=renewed)


async def refresh_on_iphone(args,serial,list_devices,connect,proxy_type):
    """Send one selected action to iOS. Only a verified, later profile counts."""
    bundle=validate_bundle_id(args.bundle)
    if (args.device!=serial or not re.fullmatch(r'(?:[a-fA-F0-9]{8}-?[a-fA-F0-9]{16}|[a-fA-F0-9]{40})',serial)
            or args.phone_route not in ('shortcut','sidestore') or not args.app_version
            or args.auto_renew or args.renew_bundle or has_pending_update(serial,bundle)):
        raise DeviceError('Choose a single LiveContainer app and confirm an iPhone refresh.')

    async def inspect_target():
        row,metadata,profiles=await read_renewal_target(serial,bundle,list_devices,connect,proxy_type)
        if row['version']!=args.app_version:
            raise DeviceError('LiveContainer version changed. Reload the app list.')
        matches=matching_device_profiles(bundle,metadata,profiles)
        profile=latest_matching_profile(matches,bundle,serial,metadata)
        if not phone_refresh_supported(bundle,profile,serial):
            raise DeviceError('A valid LiveContainer development profile is required. Check its expiry and signing account.')
        return profile,metadata

    env=await xcode_developer_environment(os.environ)
    old,metadata=await inspect_target()
    # No user-provided URLs or shell commands. Shortcuts runs on the phone,
    # not on macOS. Opening SideStore alone never counts as a renewal.
    if args.phone_route=='shortcut':
        app,url='com.apple.shortcuts','shortcuts://run-shortcut?name=Refresh%20IPA'
        instruction='Check Refresh IPA on iPhone and approve any prompts.'
    else:
        app,url=bundle,'sidestore://'
        instruction='On iPhone, open My Apps and tap the days beside LiveContainer.'
    emit('progress',text='Opening '+('Shortcuts' if args.phone_route=='shortcut' else 'SideStore')+' on iPhone…')
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    try:
        await apple_tool('/usr/bin/xcrun','devicectl','device','process','launch',
                         '--device',serial,'--payload-url',url,app,timeout=20,environment=env)
    except (DeviceError,OSError,TimeoutError) as exc:
        raise PhoneRefreshUnverified('Could not confirm launch. Unlock the iPhone and check Xcode device support. '
                                      'Check SideStore → My Apps before trying again. '+str(exc)[:300]) from exc

    async def verify():
        # Poll read-only state. SideStore may briefly replace the profile
        # between reads. Never repeat the launch or touch a signing key.
        for _ in range(12):
            await asyncio.sleep(5)
            try:
                new,_=await inspect_target()
            except RenewalTargetUnavailable:
                continue
            if profile_date(new)>profile_date(old):
                validate_profile_replacement(old,new,bundle,serial,metadata)
                emit_renewal_readback(bundle,profile_date(old).timestamp(),profile_date(new).timestamp())
                return
        raise TimeoutError()

    emit('progress',text=instruction+' Checking profile expiry…')
    try:
        await asyncio.wait_for(verify(),65)
    except Exception as exc:
        reason='No later expiry appeared within a minute.' if isinstance(exc,TimeoutError) else 'The device or profile could not be verified.'
        raise PhoneRefreshUnverified('A later compatible LiveContainer profile was not verified. '
                                     'Check SideStore → My Apps and the VPN on iPhone, then click Reload List. '
                                     +reason+' The request was not repeated.') from exc


async def renew_apps(args, serial, list_devices, connect, proxy_type, progress):
    targets = [args.bundle] if args.action == 'renew' else list(args.renew_bundle or [])
    if not args.approve_provisioning or not targets or len(targets) > 32 or len(set(targets)) != len(targets):
        raise DeviceError('Confirm a unique list of installed apps to renew (maximum 32).')
    for bundle in targets:validate_bundle_id(bundle)
    completed=0
    for bundle in targets:
        try:
            manual_single=args.action=='renew' and not getattr(args,'auto_renew',False)
            scan_guard={'enrich':True} if getattr(args,'profile_only',False) or getattr(args,'renewal_sha256',None) else {}
            row,metadata,profiles=await read_renewal_target(serial,bundle,list_devices,connect,proxy_type,allow_unknown=manual_single,**scan_guard)
            reviewed=None
            if getattr(args,'renewal_sha256',None):
                reviewed=library_entry(serial,bundle)
                if (not reviewed or reviewed[0]['sha256']!=args.renewal_sha256 or row['version']!=args.app_version
                        or text_value(metadata.get('CFBundleVersion'),'Unknown')!=args.source_build or record_build(*reviewed)!=args.source_build):
                    raise DeviceError('The reviewed archive or installed build changed. Run Smart Renew again.')
            if getattr(args,'profile_only',False) and (row['version']!=args.app_version or text_value(metadata.get('CFBundleVersion'),'Unknown')!=args.source_build or args.source_build=='Unknown' or 'profileExpiry' not in row):
                raise DeviceError('Installed version/build or profile changed. Nothing was renewed.')
            if 'profileExpiry' not in row:
                if not manual_single:
                    raise DeviceError('Unknown expiry requires individual manual Renew. Nothing was installed.')
                renewed_expiry=await recover_unknown_renewal(bundle,row,metadata,profiles,serial,list_devices,connect,proxy_type,progress,
                                             repair=getattr(args,'repair_profile_folder',False),reviewed=reviewed)
                emit_renewal_readback(bundle,None,renewed_expiry)
                completed+=1
                continue
            if getattr(args,'auto_renew',False) and not auto_renew_due(row['profileExpiry'],getattr(args,'auto_renew_hours',24)):
                raise DeviceError('Profile is no longer due for automatic renewal. Nothing was installed.')
            emit('progress',text=f'Renewing {completed+1}/{len(targets)}: {row["name"]}…')
            attempted_profile=False
            renewed_expiry=None
            try:
                old,team,identity=direct_profile_choice(bundle,metadata,profiles,serial,await local_renewal_identities())
                attempted_profile=True
                data,new=await prepare_profile_refresh(old,team,identity,bundle,serial,
                    repair=getattr(args,'repair_profile_folder',False) and not getattr(args,'auto_renew',False),metadata=metadata)
            except PROVISIONING_BLOCKERS+(ProfileFolderRepairRequired,ProfileNotExtended):
                # Pre-write: an IPA cannot fix a rejected login or an
                # unchanged Apple expiry. Do not attempt redundant signing.
                raise
            except (DeviceError,OSError,ValueError,TimeoutError) as exc:
                # Only pre-install failure may use the original archive.
                # No fallback after any profile mutation, failed ACK or readback.
                if getattr(args,'profile_only',False):
                    raise DeviceError('Profile-only renewal could not finish. No IPA was installed. '+str(exc)) from exc
                saved=library_entry(serial,bundle)
                if not saved:
                    raise DeviceError('Profile renewal could not finish. No app was reinstalled.\n\n'+str(exc)+'\n\nA newer Apple profile is required even when an IPA is available. No original IPA is required for direct profile renewal.') from exc
                record,archive=saved
                if getattr(args,'renewal_sha256',None) and saved!=reviewed:
                    raise DeviceError('The saved archive changed. Run Smart Renew again.')
                if row['version']!=record['version'] or file_digest(archive)!=record['sha256']:
                    raise DeviceError('Cached IPA version or integrity changed. Nothing was installed.')
                matches=matching_device_profiles(bundle,metadata,profiles)
                # Reject a cached signature that no longer corresponds to the
                # actual device profile. A different key could break data access.
                current=latest_matching_profile(matches,bundle,serial,metadata)
                if current is None:
                    raise DeviceError('Current signing profile could not be verified.')
                identifier,team,_,certs=profile_family(current,bundle,serial)
                if record['identity'] not in certs or record['identifier']!=identifier or record['team']!=team:
                    raise DeviceError('Cached IPA signing identity differs from the installed profile. Nothing was installed.')
                # Xcode may have changed the device state while preparing;
                # re-read it before falling back to the existing signing flow.
                fresh,fresh_meta,fresh_profiles=await read_renewal_target(serial,bundle,list_devices,connect,proxy_type,**scan_guard)
                fresh_profile=latest_matching_profile(matching_device_profiles(bundle,fresh_meta,fresh_profiles),bundle,serial,fresh_meta)
                if fresh['version']!=row['version'] or fresh['profileExpiry']!=row['profileExpiry'] or fresh_profile is None or not same_profile_family(current,fresh_profile,bundle,serial):
                    raise DeviceError('App or profile changed during provisioning. Refresh before retrying.')
                emit('progress',text='Direct profile refresh unavailable · using matching cached IPA…')
                renewal=argparse.Namespace(path=str(archive),bundle=record['original'],team=record['team'],
                                           preferred_identity=record['identity'],allow_reduced=record['allowReduced'],
                                           approve_provisioning=True,renew_after=row['profileExpiry'],
                                           renew_identifier=record['identifier'],clone=record.get('clone'),
                                           display_name=record.get('displayName'),new_bundle=record.get('customBundle'),
                                           version_override=record.get('versionOverride'),build_override=record.get('buildOverride'),cached_only=attempted_profile,
                                           renewal_guard=(row['version'],row['profileExpiry'],current,record,archive),
                                           remove_extensions=record.get('removedExtensions'))
                try:
                    renewed=await quick_install(renewal,serial,list_devices,connect,progress)
                    if isinstance(renewed,dict):
                        proof=renewed.get('profileEvidence')
                        remember_profile_evidence(serial,bundle,proof)
                        if isinstance(proof,dict):renewed_expiry=proof.get('expiry')
                except PROVISIONING_BLOCKERS+(ProfileFolderRepairRequired,InstallReadbackUnverified):
                    raise
                except (DeviceError,OSError,ValueError,TimeoutError) as fallback:
                    raise DeviceError(str(exc)+'\n\nCached IPA fallback: '+str(fallback)) from fallback
            else:
                build_guard={'expected_build':args.source_build} if getattr(args,'profile_only',False) or getattr(args,'renewal_sha256',None) else {}
                await install_profile_refresh(serial,bundle,row['version'],old,data,new,list_devices,connect,proxy_type,**build_guard)
                proof=issued_profile_evidence(new)
                remember_profile_evidence(serial,bundle,proof)
                renewed_expiry=proof['expiry']
            emit_renewal_readback(bundle,row['profileExpiry'],renewed_expiry)
            completed+=1
        except Exception as exc:
            error_type=type(exc) if isinstance(exc,PROVISIONING_BLOCKERS+(ProfileFolderRepairRequired,ProfileNotExtended,InstallReadbackUnverified)) else DeviceError
            raise error_type(f'Renewed {completed} of {len(targets)} apps. Stopped at {bundle}. No automatic retry.\n\n'+describe_error(exc,'renew')) from exc
    emit('progress',text=f'Renewed {completed} app(s). Refresh to read device profiles; launch the app to confirm.')


async def rename_saved_install(args,record,archive,serial,list_devices,connect,progress):
    """One verified private snapshot; keep the immutable library archive."""
    target=quick_requested_bundle(args)
    folder=library_folder(serial,target)
    manifest=folder/'entry.json'
    staged=folder/(uuid.uuid4().hex+'.json.tmp')
    if library_entry(serial,target)!=(record,archive):
        raise DeviceError('Saved installation changed. Refresh App Manager.')
    try:
        # Prepare the small manifest before modifying the phone. Do not remove
        # the old manifest or archive, even if signing or installation fails.
        updated=dict(record,displayName=args.display_name,installedAt=datetime.now(timezone.utc).isoformat())
        with staged.open('x',encoding='utf-8') as stream:
            os.chmod(staged,0o600)
            json.dump(updated,stream,ensure_ascii=True)
            stream.flush()
            os.fsync(stream.fileno())
        with tempfile.TemporaryDirectory(prefix='iphonemirror-rename-') as temp:
            snapshot=Path(temp)/'original.ipa'
            emit('progress',text='Verifying saved IPA for rename…')
            digest=await copy_library_source(archive,snapshot)
            if digest!=record['sha256']:
                raise DeviceError('Saved IPA changed. Nothing was installed.')
            local=argparse.Namespace(**vars(args))
            local.path=str(snapshot)
            local.remove_extensions=record.get('removedExtensions')
            signed=await quick_install(local,serial,list_devices,connect,progress)
        try:
            if library_entry(serial,target)!=(record,archive):
                raise OSError('Saved installation changed during rename')
            os.replace(staged,manifest)
        except OSError as exc:
            raise DeviceError('The app was installed, but its new display name could not be saved for renewal. Refresh before retrying. '+str(exc)) from exc
        return signed
    finally:
        staged.unlink(missing_ok=True)


async def rename_installed_app(args, serial, list_devices, connect, proxy_type, progress):
    name=validated_display_name(args.display_name)
    if not args.approve_provisioning or not name or not args.app_version:
        raise DeviceError('Confirm the new display name and target app.')
    bundle=validate_bundle_id(args.bundle)
    saved=library_entry(serial,bundle)
    if not saved:
        raise DeviceError('A matching saved original IPA is required to rename an installed app.')
    record,archive=saved
    blobs={}
    row,metadata,profiles=await read_renewal_target(serial,bundle,list_devices,connect,proxy_type,profile_blobs=blobs)
    if row['version']!=args.app_version or row['version']!=record['version']:
        raise DeviceError('Installed version or saved IPA changed. Nothing was installed.')
    current=ensure_managed_rename_identity(bundle,metadata,profiles,serial,record['team'],
                                           dict(signingIdentity=record['identity'],signingIdentifier=record['identifier']))
    if not any(r['id']==record['team'] and r['identity']==record['identity'] for r in await signing_teams(record['identity'])):
        raise DeviceError('Rename: the original Apple Development private key is unavailable in Keychain. Nothing was installed.')
    source=inspect_ipa(archive)
    build=record.get('buildOverride') or source.get('buildVersion')
    if text_value(metadata.get('CFBundleVersion'),'Unknown')!=build or build=='Unknown':
        raise DeviceError('Installed build does not match the saved IPA. Nothing was installed.')
    rename=argparse.Namespace(path=str(archive),bundle=record['original'],team=record['team'],
        preferred_identity=record['identity'],allow_reduced=record['allowReduced'],
        approve_provisioning=True,remember=True,display_name=name,new_bundle=bundle,
        version_override=record.get('versionOverride'),build_override=record.get('buildOverride'),
        require_existing=True,expected_version=row['version'],expected_build=build,
        expected_identifier=record['identifier'],expected_digest=record['sha256'],
        rename_base=current,rename_profile_data=blobs.get(current.get('UUID')))
    await rename_saved_install(rename,record,archive,serial,list_devices,connect,progress)


def update_version_key(value):
    value=validated_version(value)
    if value is None:
        raise DeviceError('A numeric IPA version and build are required for managed update.')
    parts=tuple(int(part) for part in value.split('.'))
    return parts+(0,)*(3-len(parts))


def update_is_newer(version,build,old_version,old_build):
    # Do not infer that different bytes with identical metadata were installed.
    # Distinct version/build also lets a read-only refresh reconcile an
    # interrupted update without reinstalling either archive.
    return (update_version_key(version),update_version_key(build))>(update_version_key(old_version),update_version_key(old_build))


def parse_update_targets(values):
    if not values or len(values)>32:
        raise DeviceError('Choose one to 32 installed apps to update.')
    targets=[]
    for value in values:
        try:
            item=json.loads(value)
            if not isinstance(item,dict) or set(item)!={'bundle','version','build'}:
                raise ValueError('Invalid target')
            validate_bundle_id(item['bundle'])
            update_version_key(item['version']);update_version_key(item['build'])
        except (ValueError,TypeError,KeyError,DeviceError) as exc:
            raise DeviceError('Invalid update target. Refresh App Manager.') from exc
        targets.append(item)
    if len({item['bundle'] for item in targets})!=len(targets):
        raise DeviceError('An installed app was selected twice. Nothing was installed.')
    return targets


def write_private_json(path,record):
    with path.open('x',encoding='utf-8') as stream:
        os.chmod(path,0o600)
        json.dump(record,stream,ensure_ascii=True)
        stream.flush()
        os.fsync(stream.fileno())


def record_build(record,archive):
    source=inspect_ipa(archive)
    if source['bundleID']!=record['original'] or (record.get('versionOverride') or source['version'])!=record['version']:
        raise DeviceError('Saved IPA metadata does not match its installation record.')
    return record.get('buildOverride') or source['buildVersion']


def linked_ipa_entry(serial,bundle):
    """Unverified external imports are NOT ordinary managed IPA records."""
    folder=library_folder(serial,bundle)
    try:
        manifest=folder/'linked.json'
        if folder.is_symlink() or manifest.is_symlink() or manifest.stat().st_size>16384:
            return None
        record=json.loads(manifest.read_text(encoding='utf-8'))
        if not isinstance(record,dict) or record.get('linkedBuild') in (None,'Unknown'):
            return None
        return validate_library_record(record,folder,bundle)
    except (OSError,ValueError,TypeError,KeyError,DeviceError):
        return None


def external_source_matches(source,bundle,team):
    # iLoader/Sideloadly commonly append the signing Team ID. Do not infer
    # ownership from the suffix: team comes exclusively from the live profile.
    return bundle in (source,source+'.'+team,quick_bundle_id(source,team))


def external_target(bundle,raw,profiles,serial):
    meta=raw.get(bundle,{})
    row=next((r for r in normalize_apps(raw) if r['bundleID']==bundle),None)
    old=latest_matching_profile(matching_device_profiles(bundle,meta,profiles),bundle,serial,meta)
    if not row or old is None:
        raise DeviceError('No unambiguous installed development app/profile. Refresh App Manager.')
    identifier,team,grants,_=profile_family(old,bundle,serial)
    signers=required_signer_certificates(old,meta)
    if len(signers)!=1:
        raise DeviceError('The installed signing certificate is ambiguous. Use the original signing tool.')
    reported=meta.get('SignerIdentity')
    if isinstance(reported,str) and re.fullmatch(r'(?:[0-9A-F]{40}|[0-9A-F]{64})',reported.strip().upper()):
        if not any(reported.strip().upper() in (hashlib.sha1(c).hexdigest().upper(),hashlib.sha256(c).hexdigest().upper())
                   for c in old['DeveloperCertificates']):
            raise DeviceError('The iPhone reports a different certificate from the installed profile. Refresh or use the original signing tool.')
    build=text_value(meta.get('CFBundleVersion'),'Unknown')
    if row['version']=='Unknown' or build=='Unknown':
        raise DeviceError('The installed version/build could not be verified.')
    return row,meta,old,identifier,team,next(iter(signers)),build


async def read_external_target(serial,bundle,list_devices,connect,proxy_type,*,check_source=None):
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:raise DeviceError('Device identity changed.')
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
            raw=await recovery_lookup(proxy,bundle,raw)
        profiles=await read_device_profiles(lockdown)
        state=external_target(bundle,raw,profiles,serial)
        if check_source is not None:
            linked_entitlements(bundle,state[1],state[2],profiles,serial,check_source)
        return state


async def link_existing_ipa(args,serial,list_devices,connect,proxy_type):
    bundle=validate_bundle_id(args.bundle)
    folder=library_folder(serial,bundle)
    if os.path.lexists(folder/'entry.json') or has_pending_update(serial,bundle):
        raise DeviceError('This app already has a managed or pending installation. Existing records were not changed.')
    source=inspect_ipa(args.path)
    check_source=source['bundleID'] if getattr(args,'renewal_sha256',None) else None
    row,meta,old,identifier,team,identity,build=await read_external_target(serial,bundle,list_devices,connect,proxy_type,check_source=check_source)
    if row['version']!=args.app_version or (getattr(args,'source_build',None) and build!=args.source_build):
        raise DeviceError('The selected app version or build changed. Refresh App Manager.')
    if getattr(args,'renewal_sha256',None):
        if not any(t['id']==team for t in await signing_teams(identity)):
            raise DeviceError('The signing key for the original Team is unavailable. Check Smart Renew again.')
        _,omitted=renewal_source(args.path,bundle,row['version'],build,team)
        if omitted and not args.omit_linked_extensions:raise DeviceError('Review source extensions in Smart Renew first.')
    if not external_source_matches(source['bundleID'],bundle,team):
        raise DeviceError('IPA Bundle ID does not match the installed app or its Team-suffixed ID. Choose the exact original or signed IPA.')
    if source['version']!=row['version'] or source['buildVersion']!=build:
        raise DeviceError('IPA version/build differs from the installed app. Choose the matching version and build.')
    folder.mkdir(mode=0o700,parents=True,exist_ok=True)
    if folder.is_symlink() or library_root().is_symlink():
        raise DeviceError('IPA library must not be a symbolic link.')
    previous=linked_ipa_entry(serial,bundle)
    archive=folder/(uuid.uuid4().hex+'.ipa')
    staged=folder/(uuid.uuid4().hex+'.json.tmp')
    committed=False
    try:
        digest=await copy_library_source(args.path,archive)
        if getattr(args,'renewal_sha256',None) and digest!=args.renewal_sha256:
            raise DeviceError('The reviewed IPA changed. No link was saved.')
        if inspect_ipa(archive)!=source:
            raise DeviceError('IPA changed while copying.')
        record=dict(bundle=bundle,original=source['bundleID'],customBundle=bundle,team=team,
                    identifier=identifier,identity=identity,version=row['version'],linkedBuild=build,
                    file=archive.name,sha256=digest,name=source['name'],allowReduced=True,
                    linkedAt=datetime.now(timezone.utc).isoformat())
        if getattr(args,'omit_linked_extensions',False):
            record['removedExtensions']=verify_extension_selection(source,[r['bundleID'] for r in source.get('extensions',[])])
        if not validate_library_record(record,folder,bundle):
            raise DeviceError('Linked IPA failed local validation.')
        fresh=await read_external_target(serial,bundle,list_devices,connect,proxy_type,check_source=check_source)
        if fresh!=(row,meta,old,identifier,team,identity,build) or os.path.lexists(folder/'entry.json') or has_pending_update(serial,bundle):
            raise DeviceError('Installed app or local record changed during linking. Refresh first.')
        write_private_json(staged,record)
        os.replace(staged,folder/'linked.json')
        committed=True
        if previous and previous[1]!=archive:
            with contextlib.suppress(OSError):previous[1].unlink()
    finally:
        staged.unlink(missing_ok=True)
        if not committed:archive.unlink(missing_ok=True)
    emit('progress',text='IPA linked locally · no app or profile was changed. Renew manually to check signing.')


def linked_entitlements(bundle,meta,old,profiles,serial,original=None):
    identifier,team,grants,_=profile_family(old,bundle,serial)
    if any(meta.get(k) for k in ('PlugIns','AppExtensionUUIDs','AppExtensions')):
        raise DeviceError('This external app has installed extensions. Renew it with the original signing tool.')
    for p in profiles:
        g=p.get('Entitlements') if isinstance(p,dict) else None
        appid=g.get('application-identifier') if isinstance(g,dict) else None
        if isinstance(appid,str) and (appid.startswith(identifier+'.')
                or (original and appid.partition('.')[2].startswith(original+'.') and appid!=identifier
                    and appid.partition('.')[2]!=original+'.'+team)):
            raise DeviceError('Related extension profiles exist. Use the original signing tool for this app.')
    ent=meta.get('Entitlements')
    if (not isinstance(ent,dict) or ent.get('application-identifier')!=identifier
            or ent.get('com.apple.developer.team-identifier')!=team or ent.get('get-task-allow') is not True
            or not all(k in grants and entitlement_allowed(v,grants[k]) for k,v in ent.items())):
        raise DeviceError('iPhone did not expose compatible installed entitlements. Cannot safely re-sign this external app. Use the original signing tool.')
    return ent


def linked_profile_compatible(new,old,bundle,serial,identity):
    try:
        before=profile_family(old,bundle,serial)
        after=profile_family(new,bundle,serial)
        return before[:3]==after[:3] and identity in after[3] and profile_date(new)>profile_date(old) and profile_date(new)>datetime.now(timezone.utc)
    except (DeviceError,ValueError,TypeError,KeyError,OverflowError):
        return False


async def renew_linked_ipa(args,serial,list_devices,connect,proxy_type,progress):
    """Explicit manual adoption with a valid key from the original team.
    Never change the app ID/entitlements, uninstall, or retry an interrupted upgrade.
    """
    bundle=validate_bundle_id(args.bundle)
    saved=linked_ipa_entry(serial,bundle)
    folder=library_folder(serial,bundle)
    if not saved or os.path.lexists(folder/'entry.json') or has_pending_update(serial,bundle):
        raise DeviceError('No eligible external IPA link. Refresh App Manager.')
    record,archive=saved
    if getattr(args,'renewal_sha256',None) and (record['sha256']!=args.renewal_sha256 or record['linkedBuild']!=args.source_build):
        raise DeviceError('The linked archive changed. Run Smart Renew again.')
    async def read_state(lockdown):
        if lockdown.udid!=serial:raise DeviceError('Device identity changed.')
        if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
            raise DeviceError('Enable Developer Mode before renewing.')
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
            raw=await recovery_lookup(proxy,bundle,raw)
        profiles=await read_device_profiles(lockdown)
        state=external_target(bundle,raw,profiles,serial)
        return state,linked_entitlements(bundle,state[1],state[2],profiles,serial,record['original'])
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        state,ent=await read_state(lockdown)
    row,meta,old,identifier,team,old_identity,build=state
    if (record['version']!=row['version'] or row['version']!=args.app_version or record['linkedBuild']!=build
            or (record['identifier'],record['team'],record['identity'])!=(identifier,team,old_identity)
            or not external_source_matches(record['original'],bundle,team)):
        raise DeviceError('Linked IPA or installed signing identity changed. Link the installed version again.')
    signer=next((r for r in await signing_teams(old_identity) if r['id']==team),None)
    if signer is None:
        raise DeviceError('No Apple Development private key for the original Apple Team '+team+'. Sign in to the original Team in Apple Accounts or import its certificate and private key (.p12). Linking an IPA alone cannot provide a key.')
    identity=signer['identity']
    cutoff=profile_date(old).timestamp()
    compatible=lambda p:linked_profile_compatible(p,old,bundle,serial,identity)
    name=validated_display_name(row['name'])
    with tempfile.TemporaryDirectory(prefix='iphonemirror-linked-renew-') as directory:
        work=Path(directory);snapshot=work/'original.ipa';signed=work/'signed.ipa'
        if await copy_library_source(archive,snapshot)!=record['sha256'] or record_build(record,snapshot)!=build:
            raise DeviceError('Linked IPA integrity or build changed. Nothing was installed.')
        async def provide_profile(sign_work):
            choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            return await get_quick_profile(sign_work,bundle,team,serial,preferred=identity,newer_than=cutoff,compatible=compatible,renewal_base=old)
        signing=argparse.Namespace(path=str(snapshot),output=str(signed),profile=None,bundle=record['original'],
            new_bundle=bundle,allow_reduced=True,display_name=name,renew_after=cutoff,renew_identifier=identifier,
            recovery_validator=compatible,recovery_entitlements=ent,require_no_embedded=True,
            remove_extensions=record.get('removedExtensions'))
        candidate=await sign_ipa(signing,serial,profile_provider=provide_profile,required_team=team,report=False,preferred_identity=identity)
        if (not candidate or candidate.get('bundleID')!=bundle or candidate.get('version')!=row['version']
                or candidate.get('buildVersion')!=build or candidate.get('name')!=name
                or candidate.get('signingTeam')!=team or candidate.get('signingIdentity')!=identity
                or candidate.get('signingIdentifier')!=identifier or not candidate.get('profile') or not candidate.get('resources')):
            raise DeviceError('Signed copy did not preserve the existing app identity and build. Nothing was installed.')
        promoted=dict(record,identity=identity,displayName=name,lastIssuedProfile=candidate['profileEvidence'],
                      installedAt=datetime.now(timezone.utc).isoformat())
        promoted.pop('linkedBuild',None);promoted.pop('linkedAt',None)
        if not validate_library_record(promoted,folder,bundle):
            raise DeviceError('New managed record failed validation. Nothing was installed.')
        staged=folder/(uuid.uuid4().hex+'.json.tmp')
        try:
            write_private_json(staged,promoted)
            choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
                async def confirm():
                    if linked_ipa_entry(serial,bundle)!=saved or os.path.lexists(folder/'entry.json') or has_pending_update(serial,bundle):
                        raise DeviceError('Linked record changed. Nothing was installed.')
                    current,current_ent=await read_state(lockdown)
                    if current!=state or current_ent!=ent:
                        raise DeviceError('Installed app/profile changed. Refresh before renewing.')
                    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
                await confirm()
                emit('progress',text='Original Team, app ID and entitlements checked · requesting iOS Upgrade without uninstalling…')
                await verified_install(lockdown,signed,candidate,True,serial,list_devices,progress,before_install=confirm,upgrade=True)
                await verify_installed_candidate(lockdown,proxy_type,candidate,serial,require_profile=True)
            try:
                os.replace(staged,folder/'entry.json')
            except OSError as exc:
                raise InstallReadbackUnverified('iOS verified the renewed app, but the local managed record could not be saved. The linked source is retained. Refresh and inspect the iPhone before retrying.') from exc
            with contextlib.suppress(OSError):(folder/'linked.json').unlink()
        finally:
            staged.unlink(missing_ok=True)
    emit_renewal_readback(bundle,cutoff,candidate['profileEvidence']['expiry'])
    emit('progress',text='Linked app renewed and verified · original IPA saved. Launch the app to confirm.')


def check_update_target(target,record,raw,profiles,serial):
    bundle=target['bundle']
    existing=raw.get(bundle)
    if not isinstance(existing,dict) or text_value(existing.get('CFBundleShortVersionString'),'Unknown')!=target['version'] or text_value(existing.get('CFBundleVersion'),'Unknown')!=target['build']:
        raise DeviceError('Selected app, version or build changed. Refresh App Manager.')
    return ensure_managed_rename_identity(bundle,existing,profiles,serial,record['team'],
            dict(signingIdentity=record['identity'],signingIdentifier=record['identifier']))


async def read_update_state(lockdown,proxy_type):
    async with proxy_type(lockdown=lockdown) as proxy:
        raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
    return raw,await read_device_profiles(lockdown)


async def prepare_managed_update(target,source,serial,list_devices,connect,proxy_type):
    bundle=target['bundle']
    saved=library_entry(serial,bundle)
    if not saved:
        raise DeviceError('No verified saved IPA record for this exact installed app. Refresh App Manager.')
    record,archive=saved
    if record['original']!=source['bundleID'] or record['version']!=target['version']:
        raise DeviceError('The selected app is not a matching managed installation.')
    if file_digest(archive)!=record['sha256'] or record_build(record,archive)!=target['build']:
        raise DeviceError('Saved IPA integrity or installed build differs. Nothing was installed.')
    if not update_is_newer(source['version'],source['buildVersion'],target['version'],target['build']):
        raise DeviceError('Managed update requires a newer version or build for every selected app. Nothing was installed.')
    blobs={}
    row,metadata,profiles=await read_renewal_target(serial,bundle,list_devices,connect,proxy_type,profile_blobs=blobs)
    base=check_update_target(target,record,{bundle:metadata},profiles,serial)
    if not any(r['id']==record['team'] and r['identity']==record['identity'] for r in await signing_teams(record['identity'])):
        raise DeviceError('The original Apple Development private key is unavailable. Nothing was installed.')
    # Preserve each installed display name, even for different clones. Use
    # the version/build from the incoming IPA, not old manual overrides.
    name=validated_display_name(row['name'])
    return dict(target=target,old=record,old_archive=archive,base=base,profile_data=blobs.get(base.get('UUID')),
                display=name,pending=False,committed=False)


async def stage_managed_update(plan,snapshot,source,digest,serial,allow_reduced,work):
    old=plan['old'];bundle=plan['target']['bundle'];folder=plan['old_archive'].parent
    archive=folder/(uuid.uuid4().hex+'.ipa')
    staged=folder/(uuid.uuid4().hex+'.update.tmp')
    plan.update(archive=archive,staged=staged)
    if await copy_library_source(snapshot,archive)!=digest:
        raise DeviceError('New IPA changed while staging. Nothing was installed.')
    profile_args=argparse.Namespace(rename_base=plan['base'],team=old['team'],
        preferred_identity=old['identity'],expected_identifier=old['identifier'],rename_profile_data=plan['profile_data'])
    # Reuse the installed profile only if its complete authorization, exact
    # application identifier, signing key and expiry remain compatible.
    profile_path=await prepare_rename_profile(work,profile_args,bundle,serial)
    signed=work/'signed.ipa'
    signing=argparse.Namespace(path=str(archive),output=str(signed),profile=None,bundle=source['bundleID'],
        new_bundle=bundle,allow_reduced=allow_reduced,display_name=plan['display'],
        rename_base=plan['base'],rename_identifier=old['identifier'],remove_extensions=plan.get('remove_extensions',old.get('removedExtensions')))
    async def provide_profile(_):
        return profile_path
    candidate=await sign_ipa(signing,serial,profile_provider=provide_profile,required_team=old['team'],
                             report=False,preferred_identity=old['identity'])
    if (not candidate or candidate.get('bundleID')!=bundle or candidate.get('version')!=source['version']
            or candidate.get('buildVersion')!=source['buildVersion'] or candidate.get('name')!=plan['display']
            or not candidate.get('profile') or not candidate.get('resources')
            or candidate.get('signingIdentity')!=old['identity'] or candidate.get('signingIdentifier')!=old['identifier']
            or not rename_profile_compatible(candidate.get('renameProfile'),plan['base'],bundle,serial,
                                              old['team'],old['identity'],old['identifier'])):
        raise DeviceError('Signed update did not preserve the selected app identity or requested version. Nothing was installed.')
    new=dict(old,file=archive.name,sha256=digest,version=source['version'],name=source['name'],
             allowReduced=allow_reduced,installedAt=datetime.now(timezone.utc).isoformat())
    removed=validated_removed_extensions(signing.remove_extensions)
    if removed:new['removedExtensions']=removed
    else:new.pop('removedExtensions',None)
    if isinstance(candidate.get('profileEvidence'),dict):new['lastIssuedProfile']=candidate['profileEvidence']
    new.pop('versionOverride',None);new.pop('buildOverride',None)
    if plan['display']!=source['name']:
        new['displayName']=plan['display']
    else:
        new.pop('displayName',None)
    if not validate_library_record(new,folder,bundle):
        raise DeviceError('New renewal record failed validation. Nothing was installed.')
    write_private_json(staged,new)
    plan.update(new=new,candidate=candidate,signed=signed)


async def apply_managed_update(plan,serial,list_devices,connect,proxy_type,progress):
    old=plan['old'];new=plan['new'];target=plan['target'];bundle=target['bundle']
    folder=plan['old_archive'].parent;marker=folder/UPDATE_PENDING
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:
            raise DeviceError('Device changed. No update was requested.')
        if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(),5):
            raise DeviceError('Enable Developer Mode before updating.')
        async def confirm_before_install():
            if library_entry(serial,bundle)!=(old,plan['old_archive']):
                raise DeviceError('Saved installation changed during preparation. Nothing was installed.')
            raw,profiles=await read_update_state(lockdown,proxy_type)
            current=check_update_target(target,old,raw,profiles,serial)
            if not rename_profile_compatible(plan['candidate']['renameProfile'],current,bundle,serial,
                                              old['team'],old['identity'],old['identifier']):
                raise DeviceError('Installed profile changed during preparation. Nothing was installed.')
            choose_usb(await asyncio.wait_for(list_devices(),5),serial)
            # Publish a durable journal immediately before the one allowed
            # Install request. Keep both originals if the outcome is unknown.
            journal=dict(owner=os.getpid(),old=old,new=new,oldBuild=target['build'],newBuild=plan['candidate']['buildVersion'])
            try:
                write_private_json(marker,journal)
            except FileExistsError as exc:
                raise DeviceError('Another update is already pending for this app.') from exc
            except OSError:
                # A partial journal must never permit a stale cached install.
                plan['pending']=has_pending_update(serial,bundle)
                raise
            plan['pending']=True
        # Fail before uploading when the target changed; repeat the check
        # immediately before the verified transfer is sent to iOS to install.
        raw,profiles=await read_update_state(lockdown,proxy_type)
        check_update_target(target,old,raw,profiles,serial)
        await verified_install(lockdown,plan['signed'],plan['candidate'],True,serial,list_devices,progress,
                               before_install=confirm_before_install,upgrade=True)
        if not plan['pending']:
            raise DeviceError('Update acknowledgement did not include the pre-install check. Refresh before retrying.')
        expected=dict(bundle=bundle,version=new['version'],build=plan['candidate']['buildVersion'])
        last=None
        for delay in (0,.3,.7):
            if delay:await asyncio.sleep(delay)
            try:
                raw,profiles=await read_update_state(lockdown,proxy_type)
                check_update_target(expected,new,raw,profiles,serial)
                last=None
                break
            except (DeviceError,OSError,TimeoutError) as exc:
                last=exc
        if last is not None:
            raise DeviceError('iOS acknowledged the update, but the new version/build could not be verified. Refresh App Manager; do not reinstall automatically.') from last
    # Atomic local publication only after readback. No deletion of the old
    # archive before this point, and no uninstall/rollback on any failure.
    if library_entry(serial,bundle,include_pending=True)!=(old,plan['old_archive']):
        raise DeviceError('Updated app verified, but its local record changed. Refresh App Manager.')
    os.replace(plan['staged'],folder/'entry.json')
    marker.unlink()
    plan['committed']=True
    plan['pending']=False
    with contextlib.suppress(OSError):
        plan['old_archive'].unlink()


async def managed_update_apps(args,serial,list_devices,connect,proxy_type,progress):
    if not args.approve_provisioning or not args.device or args.device!=serial:
        raise DeviceError('Confirm the selected apps and iPhone before updating.')
    targets=parse_update_targets(args.update_target)
    expected=dict(bundleID=args.bundle,version=args.app_version,buildVersion=args.source_build)
    update_version_key(expected['version']);update_version_key(expected['buildVersion'])
    plans=[];completed=[]
    try:
        with tempfile.TemporaryDirectory(prefix='iphonemirror-update-') as tmp:
            root=Path(tmp);snapshot=root/'incoming.ipa'
            digest=await copy_library_source(args.path,snapshot)
            source=inspect_ipa(snapshot)
            if any(source.get(k)!=v for k,v in expected.items()):
                raise DeviceError('The incoming IPA changed after selection. Choose it again.')
            for target in targets:
                emit('progress',text='Checking existing app '+target['bundle']+'…')
                plan=await prepare_managed_update(target,source,serial,list_devices,connect,proxy_type)
                requested=getattr(args,'remove_extensions',None)
                plan['remove_extensions']=verify_extension_selection(source,plan['old'].get('removedExtensions') if requested is None else requested)
                plans.append(plan)
            # Every selected copy must pass signing and local archive staging
            # before the first installation can change any device app.
            for index,plan in enumerate(plans):
                work=root/str(index);work.mkdir(mode=0o700)
                emit('progress',text=f'Preparing update {index+1}/{len(plans)}…')
                await stage_managed_update(plan,snapshot,source,digest,serial,bool(args.allow_reduced),work)
            for index,plan in enumerate(plans):
                emit('progress',text=f'Updating {index+1}/{len(plans)}: {plan["display"]}…')
                await apply_managed_update(plan,serial,list_devices,connect,proxy_type,progress)
                completed.append(plan['target']['bundle'])
        emit('progress',text=f'Updated and verified {len(completed)} app(s).')
    except Exception as exc:
        prefix=f'Updated and verified {len(completed)} of {len(targets)} apps. Stopped without automatic retry or uninstall.'
        if completed:prefix+='\nCompleted: '+', '.join(completed)
        if any(p['pending'] for p in plans):prefix+='\nOne installation has an unverified result. Both IPA originals were retained. Refresh App Manager to reconcile before retrying.'
        kind=type(exc) if isinstance(exc,PROVISIONING_BLOCKERS+(ProfileFolderRepairRequired,ProfileNotExtended,InstallReadbackUnverified)) else DeviceError
        raise kind(prefix+'\n\n'+describe_error(exc,'install')) from exc
    finally:
        for plan in plans:
            if not plan['committed'] and not plan['pending'] and 'archive' in plan:
                for path in (plan['archive'],plan['staged']):
                    with contextlib.suppress(OSError):path.unlink(missing_ok=True)
            elif plan['pending'] and 'staged' in plan:
                # The journal contains the new manifest; keep both archives.
                with contextlib.suppress(OSError):plan['staged'].unlink(missing_ok=True)


def abandoned_update_journal(serial,bundle):
    """Capture the journal only after its writer has exited."""
    folder=library_folder(serial,bundle);marker=folder/UPDATE_PENDING
    try:
        if folder.is_symlink() or marker.is_symlink() or not 0<marker.stat().st_size<=65536:
            return None
        data=marker.read_bytes()
        if not 0<len(data)<=65536:return None
        owner=json.loads(data)['owner']
        if type(owner) is not int or owner<=1:return None
        try:
            os.kill(owner,0)
        except ProcessLookupError:
            return data
    except (OSError,ValueError,TypeError,KeyError):
        pass
    return None


def reconcile_update_record(serial,bundle,raw,profiles,*,journal_data,allow_old=False):
    """Read-only device reconciliation after the journal writer exited.
    Automatic refresh only accepts the new version: the old version may still
    be visible while iOS is finishing an interrupted installation. Clearing
    an unresolved old version requires a separate explicit user decision.
    """
    folder=library_folder(serial,bundle);marker=folder/UPDATE_PENDING
    try:
        if not journal_data or abandoned_update_journal(serial,bundle)!=journal_data:
            return False
        journal=json.loads(journal_data)
        old=journal['old'];new=journal['new']
        old_saved=validate_library_record(old,folder,bundle);new_saved=validate_library_record(new,folder,bundle)
        if not old_saved or not new_saved or old_saved[1]==new_saved[1]:
            return False
        if any(old.get(k)!=new.get(k) for k in ('bundle','original','team','identity','identifier','clone','customBundle')):
            return False
        if not update_is_newer(new['version'],journal['newBuild'],old['version'],journal['oldBuild']):
            return False
        current=library_entry(serial,bundle,include_pending=True)
        if current!=old_saved and current!=new_saved:return False
        actual=raw.get(bundle,{})
        version=text_value(actual.get('CFBundleShortVersionString'),'Unknown')
        build=text_value(actual.get('CFBundleVersion'),'Unknown')
        if (version,build)==(new['version'],journal['newBuild']):
            chosen,unused=new_saved,old_saved
        elif allow_old and (version,build)==(old['version'],journal['oldBuild']) and current==old_saved:
            chosen,unused=old_saved,new_saved
        else:
            return False
        check_update_target(dict(bundle=bundle,version=version,build=build),chosen[0],raw,profiles,serial)
        if record_build(*chosen)!=build or file_digest(chosen[1])!=chosen[0]['sha256']:
            return False
        if current!=chosen:
            temp=folder/(uuid.uuid4().hex+'.update.tmp')
            try:
                write_private_json(temp,chosen[0]);os.replace(temp,folder/'entry.json')
            finally:
                temp.unlink(missing_ok=True)
        marker.unlink()
        with contextlib.suppress(OSError):unused[1].unlink()
        return True
    except (OSError,ValueError,TypeError,KeyError,DeviceError,AttributeError):
        return False


async def reconcile_pending_updates(lockdown,rows,serial,proxy_type):
    pending={}
    for row in rows:
        bundle=row['bundleID']
        if has_pending_update(serial,bundle):
            data=abandoned_update_journal(serial,bundle)
            if data:pending[bundle]=data
    if not pending:return None
    try:
        # The snapshot used for the list may predate the writer's exit.
        # Query again *after* obtaining the abandoned journal.
        raw,profiles=await read_update_state(lockdown,proxy_type)
    except Exception:
        return None
    for bundle,data in pending.items():
        reconcile_update_record(serial,bundle,raw,profiles,journal_data=data)
    return raw


async def review_pending_update(args,serial,list_devices,connect,proxy_type):
    if not args.approve_provisioning or args.device!=serial:
        raise DeviceError('Confirm the interrupted update review first.')
    bundle=validate_bundle_id(args.bundle)
    data=abandoned_update_journal(serial,bundle)
    if not data:
        raise DeviceError('No readable interrupted update journal, or its writer is still active. Nothing was changed.')
    choose_usb(await asyncio.wait_for(list_devices(),5),serial)
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:
            raise DeviceError('Device changed. Nothing was changed.')
        # Require two matching observations; never re-install either copy.
        first,profiles=await read_update_state(lockdown,proxy_type)
        await asyncio.sleep(1)
        raw,profiles=await read_update_state(lockdown,proxy_type)
        if first.get(bundle)!=raw.get(bundle):
            raise DeviceError('The selected app is still changing. Wait until iOS has finished and refresh.')
        choose_usb(await asyncio.wait_for(list_devices(),5),serial)
        if not reconcile_update_record(serial,bundle,raw,profiles,journal_data=data,allow_old=True):
            raise DeviceError('Cannot verify the installed version/build, signing identity and saved IPA. Both archives were kept. Nothing was installed.')
    emit('progress',text='Interrupted update reviewed · current installed IPA record verified. No app was installed or removed.')


async def duplicate_app(args, serial, list_devices, connect, proxy_type, progress):
    if not args.approve_provisioning:
        raise DeviceError('Confirm the separate app installation and Apple provisioning.')
    source=validate_bundle_id(args.bundle)
    saved=library_entry(serial,source)
    if not saved:
        raise DeviceError('Save the original IPA through Quick Install before duplicating.')
    record,archive=saved
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20),30) as lockdown:
        if lockdown.udid!=serial:
            raise DeviceError('Device changed. Refresh App Manager.')
        if lockdown.has_developer_mode and not await lockdown.get_developer_mode_status():
            raise DeviceError('Enable Developer Mode first.')
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await proxy.get_apps(application_type='User')
        row=next((r for r in normalize_apps(raw) if r['bundleID']==source),None)
        if not row or row['version']!=record['version']:
            raise DeviceError('Installed version is not the saved original. Refresh first.')
    if file_digest(archive)!=record['sha256']:
        raise DeviceError('Saved IPA has changed.')
    clone=uuid.uuid4().hex
    target=quick_bundle_id(record['original'],record['team'],clone)
    if target==source or target in raw or library_entry(serial,target):
        raise DeviceError('Clone ID collision. Nothing was installed.')
    new=argparse.Namespace(path=str(archive),bundle=record['original'],team=record['team'],
                           preferred_identity=record['identity'],allow_reduced=record['allowReduced'],
                           approve_provisioning=True,remember=True,clone=clone,
                           display_name=validated_display_name(getattr(args,'display_name',None)) or record.get('displayName'),
                           version_override=record.get('versionOverride'),build_override=record.get('buildOverride'),
                           remove_extensions=record.get('removedExtensions'))
    await install_and_remember(new,serial,list_devices,connect,progress)


def safe_remote_path(scope, raw):
    roots = {'photos': '/DCIM', 'documents': '/Documents', 'crash': '/'}
    root = roots.get(scope)
    if not root or not isinstance(raw, str) or len(raw) > 1024 or not raw.startswith('/'):
        raise DeviceError('Invalid remote file path.')
    parts = raw[1:].split('/')
    if any(not p or p in ('.', '..') or '\\' in p or any(ord(c) < 32 for c in p) for p in parts):
        raise DeviceError('Unsafe remote path.')
    if root != '/' and raw != root and not raw.startswith(root + '/'):
        raise DeviceError('Path is outside the permitted user folder.')
    return raw


def remote_child(scope, directory, name):
    if not isinstance(name, str) or '/' in name:
        raise DeviceError('Invalid remote filename.')
    return safe_remote_path(scope, directory + '/' + name)


async def remote_stat_tree(afc, scope, path, directory=False):
    path = safe_remote_path(scope, path)
    parts = path[1:].split('/')
    for i in range(1, len(parts)+1):
        current = '/' + '/'.join(parts[:i])
        info = await asyncio.wait_for(afc.stat(current), 5)
        kind = info.get('st_ifmt')
        if i < len(parts) or directory:
            if kind != 'S_IFDIR':
                raise DeviceError('Remote directory is not a regular directory.')
        elif kind not in ('S_IFREG', 'S_IFDIR'):
            raise DeviceError('Symbolic links and special files are not supported.')
    return info


async def browse_remote(afc, scope, directory, page):
    await remote_stat_tree(afc, scope, directory, directory=True)
    names = await asyncio.wait_for(afc.listdir(directory), 10)
    names = sorted(set(n for n in names if isinstance(n, str)), key=lambda n: (n.casefold(),n))
    if page < 0 or page > 10000:
        raise DeviceError('Invalid file page.')
    items=[]
    for name in names[page*100:(page+1)*100]:
        try:
            child=remote_child(scope, directory, name)
            info=await asyncio.wait_for(afc.stat(child), 3)
            kind=info.get('st_ifmt')
            if kind in ('S_IFREG','S_IFDIR'):
                items.append(dict(name=name,directory=kind=='S_IFDIR',size=max(0,int(info.get('st_size',0)))))
        except Exception:
            continue
    emit('files',files=items,more=len(names)>(page+1)*100)


async def download_remote(afc, scope, remote, output):
    info=await remote_stat_tree(afc,scope,remote)
    size=info.get('st_size')
    if info.get('st_ifmt')!='S_IFREG' or type(size) is not int or not 0<=size<=MAX_IPA:
        raise DeviceError('Choose a regular file no larger than 2 GiB.')
    target=Path(output)
    if target.exists() or target.is_symlink() or not target.parent.is_dir():
        raise DeviceError('Choose a new local filename. Existing files are never overwritten.')
    fd,tmp=tempfile.mkstemp(prefix='.iphonemirror-file-',dir=target.parent)
    handle=None
    try:
        with os.fdopen(fd,'wb') as stream:
            handle=await afc.fopen(remote,'r')
            copied=0
            while copied<size:
                chunk=await asyncio.wait_for(afc.fread(handle,min(TRANSFER_CHUNK,size-copied)),20)
                if not chunk or len(chunk)>size-copied:
                    raise DeviceError('Remote file changed or download was interrupted.')
                stream.write(chunk);copied+=len(chunk)
                emit('progress',text='Downloading file…',percent=100*copied/max(1,size))
            after=await asyncio.wait_for(afc.stat(remote),5)
            if after.get('st_size')!=size or after.get('st_mtime')!=info.get('st_mtime'):
                raise DeviceError('Remote file changed during download.')
        await afc.fclose(handle);handle=None
        os.link(tmp,target)
    finally:
        if handle is not None:
            with contextlib.suppress(Exception):
                await afc.fclose(handle)
        Path(tmp).unlink(missing_ok=True)


async def upload_remote(afc, scope, directory, source, exact_name=None):
    if scope!='documents':
        raise DeviceError('Camera roll is read-only. Upload only to an app that exposes shared Documents.')
    await remote_stat_tree(afc,scope,directory,directory=True)
    path=Path(source)
    if not path.is_file() or not 0<=path.stat().st_size<=MAX_IPA:
        raise DeviceError('Choose a regular local file no larger than 2 GiB.')
    size=path.stat().st_size
    # Unique destination prevents accidental replacement by another transfer.
    remote=remote_child(scope,directory,exact_name if exact_name is not None else uuid.uuid4().hex[:8]+'-'+path.name)
    stage=remote_child(scope,directory,'.iphonemirror-'+uuid.uuid4().hex)
    handle=None
    created=False
    try:
        if await afc.exists(stage) or await afc.exists(remote):
            raise DeviceError('Destination already exists.')
        digest=hashlib.sha256();copied=0
        handle=await afc.fopen(stage,'w');created=True
        with path.open('rb') as stream:
            while chunk:=stream.read(TRANSFER_CHUNK):
                copied+=len(chunk)
                if copied>size:
                    raise DeviceError('Local file changed during upload.')
                digest.update(chunk)
                await asyncio.wait_for(afc.fwrite(handle,chunk),20)
                emit('progress',text='Uploading file…',percent=80*copied/max(1,size))
        await afc.fclose(handle);handle=None
        if copied!=size or (await afc.stat(stage)).get('st_size')!=size:
            raise DeviceError('Uploaded file size does not match.')
        check=hashlib.sha256();read=0
        handle=await afc.fopen(stage,'r')
        while read<size:
            chunk=await asyncio.wait_for(afc.fread(handle,min(TRANSFER_CHUNK,size-read)),20)
            if not chunk or len(chunk)>size-read:
                raise DeviceError('Uploaded file readback incomplete.')
            read+=len(chunk);check.update(chunk)
        await afc.fclose(handle);handle=None
        if check.digest()!=digest.digest() or await afc.exists(remote):
            raise DeviceError('Uploaded file verification failed or destination exists.')
        await afc.rename(stage,remote)
        emit('progress',text='Saved as '+remote.rsplit('/',1)[1],percent=100)
    finally:
        if handle is not None:
            with contextlib.suppress(Exception):
                await afc.fclose(handle)
        with contextlib.suppress(Exception):
            if created and await afc.exists(stage):
                await afc.rm_single(stage)


async def file_operation(lockdown,args):
    from pymobiledevice3.services.afc import AfcService
    if args.scope=='documents':
        from pymobiledevice3.services.house_arrest import HouseArrestService
        service=await HouseArrestService.create(lockdown,validate_bundle_id(args.bundle),documents_only=True)
    elif args.scope=='photos':
        service=AfcService(lockdown)
    else:
        raise DeviceError('Choose a supported user folder.')
    async with service as afc:
        remote=safe_remote_path(args.scope,args.remote)
        if args.action=='file-list':
            await browse_remote(afc,args.scope,remote,args.page)
        elif args.action=='file-download':
            if not args.output:raise DeviceError('Choose a local destination.')
            await download_remote(afc,args.scope,remote,args.output)
        else:
            if not args.path:raise DeviceError('Choose a local file.')
            await upload_remote(afc,args.scope,remote,args.path)


# Backup only documents exposed by House Arrest. No keychain, preferences,
# private Library, app binary or other apps. Opaque zip entry names avoid
# host filesystem normalization/path traversal when reading a backup.
BACKUP_LIMIT=2*1024**3
BACKUP_COUNT=2000


def backup_path(relative):
    if not isinstance(relative,str) or not relative or relative.startswith('/'):
        raise DeviceError('Invalid backup path.')
    return safe_remote_path('documents','/Documents/'+relative)


def backup_key(path):
    return unicodedata.normalize('NFC',path).casefold()


async def document_tree(afc):
    queue=['/Documents'];entries=[];seen=set();total=0
    while queue:
        directory=queue.pop(0)
        await remote_stat_tree(afc,'documents',directory,directory=True)
        names=await asyncio.wait_for(afc.listdir(directory),10)
        for name in sorted(names):
            path=remote_child('documents',directory,name)
            key=backup_key(path)
            if key in seen or len(seen)>=BACKUP_COUNT or path.count('/')>24:
                raise DeviceError('Backup folder is too large or has ambiguous paths.')
            seen.add(key)
            info=await remote_stat_tree(afc,'documents',path)
            kind=info.get('st_ifmt')
            if kind=='S_IFDIR':
                entries.append(dict(path=path[11:],directory=True));queue.append(path)
            elif kind=='S_IFREG':
                size=info.get('st_size')
                if type(size) is not int or size<0 or total+size>BACKUP_LIMIT:
                    raise DeviceError('Shared Documents exceed the 2 GiB backup limit.')
                total+=size;entries.append(dict(path=path[11:],directory=False,size=size))
            else:
                raise DeviceError('Special files cannot be backed up.')
    return entries


async def create_documents_backup(afc,output,serial,bundle,version):
    target=Path(output)
    if target.exists() or target.is_symlink() or not target.parent.is_dir():
        raise DeviceError('Choose a new backup filename.')
    entries=await document_tree(afc)
    with tempfile.TemporaryDirectory(prefix='.iphonemirror-backup-',dir=target.parent) as work:
        work=Path(work);temp=work/'backup.zip'
        with zipfile.ZipFile(temp,'w',compression=zipfile.ZIP_STORED,allowZip64=True) as archive:
            for i,entry in enumerate(entries):
                if entry['directory']:continue
                local=work/'data'
                await download_remote(afc,'documents',backup_path(entry['path']),local)
                if local.stat().st_size!=entry['size']:
                    raise DeviceError('Document changed during backup.')
                entry['sha256']=file_digest(local);entry['member']=f'files/{i}'
                archive.write(local,entry['member']);local.unlink()
            manifest=dict(schema=1,device=serial,bundle=bundle,version=version,entries=entries)
            archive.writestr('manifest.json',json.dumps(manifest,ensure_ascii=True))
        os.chmod(temp,0o600);os.link(temp,target)
    emit('progress',text=f'Backup saved · {len(entries)} documents and folders')


def validate_backup(archive,serial,bundle,version):
    infos=archive.infolist()
    if len(infos)>BACKUP_COUNT+1 or len({i.filename for i in infos})!=len(infos):
        raise DeviceError('Invalid backup archive entries.')
    info=archive.getinfo('manifest.json')
    if info.file_size>4*1024**2:
        raise DeviceError('Backup manifest is too large.')
    record=json.loads(archive.read(info))
    if not isinstance(record,dict) or record.get('schema')!=1 or record.get('device')!=serial or record.get('bundle')!=bundle or record.get('version')!=version:
        raise DeviceError('Backup belongs to a different device, app or version.')
    entries=record.get('entries')
    if not isinstance(entries,list) or len(entries)>BACKUP_COUNT:
        raise DeviceError('Invalid backup manifest.')
    seen=set();members={'manifest.json'};dirs={'/Documents'};total=0
    for entry in entries:
        if not isinstance(entry,dict) or type(entry.get('directory')) is not bool:
            raise DeviceError('Invalid backup item.')
        path=backup_path(entry.get('path'))
        key=backup_key(path)
        if key in seen or path.count('/')>24:
            raise DeviceError('Duplicate or nested backup path.')
        seen.add(key)
        if entry['directory']:
            dirs.add(path)
        else:
            size=entry.get('size');member=entry.get('member');digest=entry.get('sha256')
            if type(size) is not int or size<0 or total+size>BACKUP_LIMIT or not isinstance(member,str) or not re.fullmatch(r'files/[0-9]+',member) or member in members or not isinstance(digest,str) or not re.fullmatch(r'[0-9a-f]{64}',digest):
                raise DeviceError('Invalid backup file metadata.')
            item=archive.getinfo(member)
            if item.file_size!=size or item.compress_type!=zipfile.ZIP_STORED or item.flag_bits&1:
                raise DeviceError('Invalid backup file entry.')
            members.add(member);total+=size
    if members!={i.filename for i in infos} or any(backup_path(e['path']).rsplit('/',1)[0] not in dirs for e in entries):
        raise DeviceError('Unexpected backup members or missing parent folders.')
    return entries


async def restore_documents_backup(afc,source,serial,bundle,version):
    # Validate all bytes and paths before creating any remote file. Restore
    # only into the same app/version on the same iPhone; no destructive merge.
    source=Path(source)
    if source.is_symlink() or not source.is_file() or source.stat().st_size>BACKUP_LIMIT+16*1024**2:
        raise DeviceError('Choose a valid local backup ZIP within the size limit.')
    with zipfile.ZipFile(source) as archive,tempfile.TemporaryDirectory(prefix='iphonemirror-restore-') as temp:
        entries=validate_backup(archive,serial,bundle,version)
        local=Path(temp)
        for e in entries:
            if e['directory']:continue
            path=local/e['member'].split('/')[1]
            with archive.open(e['member']) as src,path.open('xb') as dst:
                shutil.copyfileobj(src,dst,TRANSFER_CHUNK)
            if path.stat().st_size!=e['size'] or file_digest(path)!=e['sha256']:
                raise DeviceError('Backup file hash does not match.')
        await remote_stat_tree(afc,'documents','/Documents',directory=True)
        # Check all existing destinations, including parent types, first.
        for e in sorted(entries,key=lambda x:x['path'].count('/')):
            path=backup_path(e['path'])
            if await afc.exists(path):
                if not e['directory']:
                    raise DeviceError('Restore would overwrite '+e['path']+'. Nothing restored.')
                await remote_stat_tree(afc,'documents',path,directory=True)
        restored=0
        try:
            for e in sorted((x for x in entries if x['directory']),key=lambda x:x['path'].count('/')):
                path=backup_path(e['path'])
                if not await afc.exists(path):
                    await remote_stat_tree(afc,'documents',path.rsplit('/',1)[0],directory=True)
                    await afc.makedirs(path)
                await remote_stat_tree(afc,'documents',path,directory=True)
            for e in entries:
                if e['directory']:continue
                remote=backup_path(e['path']);directory,name=remote.rsplit('/',1)
                await upload_remote(afc,'documents',directory,local/e['member'].split('/')[1],exact_name=name)
                restored+=1
        except Exception as exc:
            raise DeviceError(f'Restored {restored} file(s) before stopping. Existing files were not intentionally replaced. Check the app before retrying: '+str(exc)) from exc
    emit('progress',text=f'Restored {restored} file(s)')


async def backup_operation(lockdown,args,serial,proxy_type):
    from pymobiledevice3.services.house_arrest import HouseArrestService
    bundle=validate_bundle_id(args.bundle)
    async with proxy_type(lockdown=lockdown) as proxy:
        rows=normalize_apps(await proxy.get_apps(application_type='User'))
    row=next((r for r in rows if r['bundleID']==bundle),None)
    if not row or row['version']!=args.app_version:
        raise DeviceError('App or version changed. Refresh before backup or restore.')
    async with await HouseArrestService.create(lockdown,bundle,documents_only=True) as afc:
        if args.action=='backup':
            if not args.output:raise DeviceError('Choose a backup destination.')
            await create_documents_backup(afc,args.output,serial,bundle,row['version'])
        else:
            if not args.path or not args.approve_restore:raise DeviceError('Confirm restoring missing Documents first.')
            await restore_documents_backup(afc,args.path,serial,bundle,row['version'])


CRASH_EXTENSIONS=('.ips','.crash','.panic','.diag')


async def crash_operation(lockdown,args):
    from pymobiledevice3.services.crash_reports import CrashReportsManager
    async with CrashReportsManager(lockdown) as manager:
        afc=manager.afc
        if args.action=='crash-list':
            # Bounded directory scan; never flush, erase or change crash reports.
            queue=[('',0)];items=[];visited=0
            while queue and visited<1500:
                directory,depth=queue.pop(0)
                names=await asyncio.wait_for(afc.listdir(directory or '/'),10)
                for name in sorted(names,reverse=True):
                    if visited>=1500:break
                    visited+=1
                    try:
                        if not isinstance(name,str) or '/' in name:continue
                        path=safe_remote_path('crash',directory+'/'+name)
                        info=await asyncio.wait_for(afc.stat(path),3)
                        if info.get('st_ifmt')=='S_IFDIR' and depth<2:
                            queue.append((path,depth+1))
                        elif info.get('st_ifmt')=='S_IFREG' and path.lower().endswith(CRASH_EXTENSIONS):
                            size=info.get('st_size')
                            if type(size) is int and 0<=size<=32*1024**2:
                                items.append(dict(name=path,directory=False,size=size))
                    except Exception:
                        continue
            items.sort(key=lambda r:r['name'].rsplit('/',1)[-1],reverse=True)
            emit('files',files=items[:300],more=visited>=1500 or len(items)>300)
            return
        path=safe_remote_path('crash',args.remote)
        info=await remote_stat_tree(afc,'crash',path)
        size=info.get('st_size')
        if not path.lower().endswith(CRASH_EXTENSIONS) or info.get('st_ifmt')!='S_IFREG' or type(size) is not int or not 0<=size<=32*1024**2:
            raise DeviceError('Not a supported crash report (maximum 32 MiB).')
        if args.action=='crash-export':
            if not args.output:raise DeviceError('Choose an export filename.')
            await download_remote(afc,'crash',path,args.output)
        else:
            with tempfile.TemporaryDirectory() as temp:
                local=Path(temp)/'report'
                await download_remote(afc,'crash',path,local)
                with local.open('rb') as stream:
                    data=stream.read(256*1024)
                text=data.decode('utf-8',errors='replace')
                if size>len(data):text+='\n\n[Preview truncated; export for the complete report.]'
                emit('crash',text=text)


async def live_logs(lockdown, query):
    from pymobiledevice3.services.syslog import SyslogService
    query=(query or '')[:200].casefold()
    count=0
    async with SyslogService(lockdown) as service:
        try:
            async with asyncio.timeout(30):
                async for line in service.watch():
                    if isinstance(line,bytes):
                        line=line.decode('utf-8',errors='replace')
                    if not isinstance(line,str) or query not in line.casefold():
                        continue
                    # Log text can contain private data; no file or cloud copy.
                    line=''.join(c if c=='\t' or ord(c)>=32 else ' ' for c in line)[:2000]
                    emit('log',text=line);count+=1
                    if count>=600:break
        except TimeoutError:
            pass
    emit('progress',text=f'Log capture finished · {count} lines')


def smart_candidate(source,bundle,serial):
    """Candidate discovery is not proof of signing ownership."""
    saved=library_entry(serial,bundle,include_pending=True)
    if saved and saved[0]['original']==source:return True
    if bundle==source:return True
    suffix=bundle.removeprefix(source+'.')
    if bundle.startswith(source+'.') and TEAM_ID.fullmatch(suffix):return True
    quick=re.fullmatch(r'com\.iphonemirror\.personal\.([a-z0-9]{10})\.a[0-9a-f]{32}',bundle)
    return bool(quick and quick_bundle_id(source,quick.group(1).upper())==bundle)


def smart_sign_report(source,serial,raw,profiles,identities,teams,developer_mode=None,source_error=None):
    """Read-only recommendations. Actual actions must repeat their own preflight."""
    options=[]
    extension_count=len(source.get('extensions',[]))
    available_teams={t['id'] for t in teams}
    rows=normalize_apps(raw)
    known_signed=sum(bool(matching_device_profiles(row['bundleID'],raw[row['bundleID']],profiles)) for row in rows)
    def add(kind,label,detail,row=None,team=None):
        item=dict(kind=kind,label=label,detail=detail)
        if row:
            item.update(bundleID=row['bundleID'],version=row['version'],
                        build=text_value(raw[row['bundleID']].get('CFBundleVersion'),'Unknown'))
        if team:item['team']=team
        if source_error and kind in ('update','link','new'):
            item.update(kind='blocked',label='IPA needs attention · '+label,detail=source_error+' '+detail)
        if developer_mode is False and kind in ('profile','cached','update','linked','link','new'):
            item.update(kind='blocked',label='Enable Developer Mode · '+label,
                        detail='Enable Developer Mode on iPhone before signing or renewing. '+detail)
        options.append(item)
    for row in rows:
        bundle=row['bundleID']; meta=raw[bundle]
        if not smart_candidate(source['bundleID'],bundle,serial):continue
        name=row['name'];build=text_value(meta.get('CFBundleVersion'),'Unknown')
        exact=source['version']==row['version'] and source['buildVersion']==build and build!='Unknown'
        pending=has_pending_update(serial,bundle)
        saved=library_entry(serial,bundle)
        old=latest_matching_profile(matching_device_profiles(bundle,meta,profiles),bundle,serial,meta)
        direct_error=''
        try:
            _,team,key=direct_profile_choice(bundle,meta,profiles,serial,identities)
            if build=='Unknown' or row['version']=='Unknown':
                raise DeviceError('Installed version/build unavailable. Refresh before renewing.')
            add('profile','Renew without IPA · '+name,
                'Original signing key and compatible profile found. Refresh the installed version only; no IPA or reinstall. Apple must issue a newer profile.',row,team)
        except DeviceError as exc:direct_error=str(exc)
        if pending:
            add('blocked','Review interrupted update · '+name,
                'A previous update is not verified. Review it in App Manager before any IPA operation.',row)
            continue
        if saved:
            record,archive=saved
            try:
                if record['original']!=source['bundleID'] or record['version']!=row['version'] or record_build(record,archive)!=build:
                    raise DeviceError('Saved IPA identity, version or build differs from the installed app.')
                if record['team'] not in available_teams:
                    raise DeviceError('No usable development key for the original Apple Team.')
                select_signing_identity(identities,{record['identity']})
                check_update_target(dict(bundle=bundle,version=row['version'],build=build),record,raw,profiles,serial)
                if update_is_newer(source['version'],source['buildVersion'],row['version'],build):
                    add('update','Re-sign & update · '+name,
                        'Newer IPA. Keep the original Bundle ID, saved signing identity and installed display name. Archive integrity and capabilities are checked again before signing.',row,record['team'])
                if direct_error:
                    add('cached','Renew saved IPA · '+name,
                        'Original managed IPA and signing identity found. Renew the installed version using the saved archive, not the selected file. Archive integrity is checked before signing.',row,record['team'])
            except (DeviceError,OSError,ValueError,TypeError) as exc:
                add('blocked','Managed signing needs attention · '+name,str(exc),row,record.get('team'))
            continue
        if old and direct_error and phone_refresh_supported(bundle,old,serial) and profile_date(old)>datetime.now(timezone.utc):
            add('phone','Refresh on iPhone · '+name,
                'For LiveContainer + SideStore, use SideStore or your configured shortcut with the VPN connected. No IPA or Mac key required.',row)
        if not direct_error:continue
        try:
            if os.path.lexists(library_folder(serial,bundle)/'entry.json'):
                raise DeviceError('Existing managed record needs repair; do not overwrite it.')
            _,_,old,identifier,team,old_identity,build=external_target(bundle,raw,profiles,serial)
            if not external_source_matches(source['bundleID'],bundle,team):
                raise DeviceError('Source Bundle ID does not match the installed app and verified Apple Team.')
            if not exact:
                raise DeviceError('For an external app, select the exact installed version/build. External newer-version updates are not supported.')
            linked_entitlements(bundle,meta,old,profiles,serial,source['bundleID'])
            if team not in available_teams:
                raise DeviceError('Original Apple Team '+team+' has no usable local development private key. Sign in to that Team in Apple Accounts or import its own certificate/private key (.p12). IPA alone cannot supply a key.')
            linked=linked_ipa_entry(serial,bundle)
            if linked:
                try:
                    cached_source=inspect_ipa(linked[1])
                    omitted=set(linked[0].get('removedExtensions') or [])
                    if cached_source['buildVersion']!=build or cached_source['version']!=row['version'] or cached_source['bundleID']!=linked[0]['original'] or any(ext['bundleID'] not in omitted for ext in cached_source.get('extensions',[])):
                        linked=None
                except (DeviceError,OSError,ValueError,TypeError):linked=None
            if linked and linked[0]['version']==row['version'] and linked[0].get('linkedBuild')==build and linked[0]['original']==source['bundleID'] and (linked[0]['identifier'],linked[0]['team'],linked[0]['identity'])==(identifier,team,old_identity):
                add('linked','Re-sign linked IPA · '+name,
                    'A matching linked archive and valid key from the original Team exist. The saved link, not this selected file, is used; exact entitlements and a newer profile are required.',row,team)
            else:
                detail='Exact installed version/build and a usable key from the original Team found. Link this IPA locally, then manually Renew using that Team and matching entitlements.'
                if extension_count:detail+=' Source extensions must be explicitly omitted because no installed extensions were verified.'
                add('link','Link IPA & re-sign · '+name,detail,row,team)
        except (DeviceError,OSError,ValueError,TypeError) as exc:
            add('blocked','Existing app needs attention · '+name,str(exc)+' Mac profile check: '+direct_error,row)
    matched=any(o.get('bundleID') for o in options)
    if available_teams:
        add('new','Sign & install new copy',
            'Create a separate unique Bundle ID with fresh app data. This does not renew, replace or delete an existing app. A free account needs an available app slot and App IDs; each kept extension may require another ID. '
            + (f'{known_signed} development-profile apps detected; the free-device limit may already be reached.' if known_signed>=3 else 'Apple confirms available capacity only during provisioning/installation.'))
    else:
        add('blocked','Set up Apple Development signing',
            'No usable Apple Development private key was found. Open Apple Accounts and create or import a key. Existing app renewal requires its original Team.')
    priority={'update':0,'profile':1,'cached':2,'linked':3,'link':4,'phone':5,'blocked':6,'new':7}
    # When there is no identified installed match, a new installation is the
    # recommendation; otherwise never default to a separate copy over a blocker.
    options.sort(key=lambda o:priority[o['kind']])
    if not matched:options.sort(key=lambda o:o['kind']!='new')
    summary=f"{len(available_teams)} local signing Team(s) · {extension_count} IPA extension(s) · "+('installed candidate found' if matched else 'no installed candidate')
    summary+=f' · {known_signed} development app(s)'
    if source_error:summary+=' · main executable check failed'
    return dict(deviceID=serial,bundleID=source['bundleID'],version=source['version'],build=source['buildVersion'],
                summary=summary,options=options)


def smart_ipa_executable_error(path):
    # Inspect the main Mach-O directly in the archive. No extraction, signing
    # or executable launch. Full embedded-code audit remains at actual signing.
    try:
        with zipfile.ZipFile(path) as archive:
            plist=next(i for i in archive.infolist() if len(i.filename.split('/'))==3 and i.filename.startswith('Payload/') and i.filename.endswith('.app/Info.plist'))
            info=plistlib.loads(archive.read(plist))
            executable=archive.getinfo(plist.filename.rsplit('/',1)[0]+'/'+info['CFBundleExecutable'])
            with archive.open(executable) as f:check_macho_stream(f,executable.file_size)
    except (DeviceError,OSError,ValueError,KeyError,StopIteration,RuntimeError,zipfile.BadZipFile) as exc:
        return str(exc) if isinstance(exc,DeviceError) else 'The main executable could not be checked. Choose a valid IPA.'
    return None


async def read_smart_sign(args,serial,connect,proxy_type):
    source=inspect_ipa(args.path)
    source_error=smart_ipa_executable_error(args.path)
    identities=await local_renewal_identities()
    teams=await signing_teams()
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20,autopair=False),30) as lockdown:
        if lockdown.udid!=serial:raise DeviceError('Device identity changed. Refresh App Manager.')
        mode=await asyncio.wait_for(lockdown.get_developer_mode_status(),5) if lockdown.has_developer_mode else None
        async with proxy_type(lockdown=lockdown) as proxy:
            raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
            candidates=[r['bundleID'] for r in normalize_apps(raw) if smart_candidate(source['bundleID'],r['bundleID'],serial)]
            if len(candidates)>32:raise DeviceError('More than 32 matching copies. Use App Manager to select a specific app.')
            # Bulk lookup in snapshot normally provides the fields. Request
            # additional metadata only on relevant installations when needed.
            for bundle in candidates:
                if not raw[bundle].get('Entitlements') or not raw[bundle].get('SignerIdentity'):
                    raw=await recovery_lookup(proxy,bundle,raw)
        profiles=await read_device_profiles(lockdown)
    report=smart_sign_report(source,serial,raw,profiles,identities,teams,mode,source_error)
    rows=annotate_library(annotate_profile_expiry(normalize_apps(raw),raw,profiles,serial,identities),serial,raw)
    emit('smart-sign',smartSign=report,apps=rows)


def renewal_sources(search, *, include_ipa=True, include_backups=True, seconds=20, max_entries=500000):
    """Look for regular files in this user's home. Never open PKCS#12 files."""
    home=Path.home()
    deadline=time.monotonic()+seconds
    seen=set()
    checked=0
    visited=0
    queue=deque([home])
    # Keep device-scoped library records and interrupted installs private to
    # their existing validation path. Never rediscover an unverified archive.
    excluded={library_root(),home/'.Trash'}
    priority={'Downloads':0,'Desktop':1,'Documents':2,'Library':3}
    while queue:
        folder=queue.popleft()
        if time.monotonic()>=deadline:
            search['partial']=True
            return
        try:
            if folder.is_symlink():continue
            children=[]
            with os.scandir(folder) as entries:
                for entry in entries:
                    visited+=1
                    if visited>max_entries or time.monotonic()>=deadline:
                        search['partial']=True
                        return
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            path=Path(entry.path)
                            if path not in excluded:children.append(path)
                            continue
                        suffix=entry.name.lower()
                        backup=include_backups and suffix.endswith('.p12')
                        if not backup and not (include_ipa and suffix.endswith('.ipa')):continue
                        info=entry.stat(follow_symlinks=False)
                        if not stat.S_ISREG(info.st_mode) or not info.st_size:continue
                        if getattr(info,'st_flags',0) & getattr(stat,'SF_DATALESS',0x40000000):
                            search['partial']=True
                            continue
                        # Paths go only to the native review dialog. Skip file
                        # names which could forge lines or fail JSON decoding.
                        if not entry.path.isprintable() or len(entry.path)>4096:
                            search['partial']=True
                            continue
                        identity=(info.st_dev,info.st_ino,backup)
                        if identity in seen:continue
                        seen.add(identity)
                        if backup:
                            if len(search['backups'])<32:search['backups'].append(entry.path)
                            else:search['partial']=True
                        elif info.st_size>MAX_IPA:
                            search['partial']=True
                        else:
                            if checked>=256:
                                search['partial']=True
                                continue
                            checked+=1
                            yield Path(entry.path)
                    except OSError:
                        search['partial']=True
            if folder==home:
                children.sort(key=lambda path:priority.get(path.name,4))
            queue.extend(children)
        except OSError:
            search['partial']=True


def renewal_search(bundle,version,build,team,*,include_ipa=True,include_backups=True):
    """Return metadata candidates, never authorize signing from discovery."""
    search=dict(backups=[],ipas=[],partial=False,lookedForBackups=include_backups)
    targets='signing backups and matching IPAs' if include_backups and include_ipa else ('signing backups' if include_backups else 'matching IPAs')
    emit('progress',text='Searching your home folder for '+targets+'…')
    for path in renewal_sources(search,include_ipa=include_ipa,include_backups=include_backups):
        try:
            renewal_source(path,bundle,version,build,team)
            if len(search['ipas'])<20:search['ipas'].append(str(path))
            else:search['partial']=True
        except (DeviceError,ValueError,TypeError,KeyError,zipfile.BadZipFile,RuntimeError):
            continue
        except OSError:
            search['partial']=True
    search['backups'].sort(key=str.casefold)
    search['ipas'].sort(key=str.casefold)
    return search


def renewal_source(path,bundle,version,build,team):
    path=Path(path)
    if path.is_symlink() or not path.is_file():
        raise DeviceError('Choose a regular IPA file.')
    source=inspect_ipa(path)
    if not external_source_matches(source['bundleID'],bundle,team) or (source['version'],source['buildVersion'])!=(version,build):
        raise DeviceError('Choose the IPA matching this Bundle ID, version and build.')
    failure=smart_ipa_executable_error(path)
    if failure:raise DeviceError(failure)
    omitted=verify_extension_selection(source,[r['bundleID'] for r in source.get('extensions',[])])
    return source['bundleID'],omitted


def smart_renewal_plan(serial,row,meta,profiles,identities,teams,mode=None,chosen=None):
    """Assess one live installation. Only the last route can request an IPA."""
    bundle=row['bundleID'];version=row['version']
    build=text_value(meta.get('CFBundleVersion'),'Unknown')
    team=None
    search=None
    available={fingerprint.upper() for fingerprint,_ in IDENTITY_RE.findall(identities)}
    key_status=None
    original_available=False
    def result(route,detail,**extra):
        report=dict(deviceID=serial,app=row,build=build,route=route,detail=detail,team=team,**extra)
        if search is not None:report['search']=search
        if key_status:report['keyStatus']=key_status
        return report
    if mode is False:
        return result('blocked','Enable Developer Mode on the iPhone and try again.')
    if meta.get('IsAppStoreVendable') is True or meta.get('iTunesMetadata'):
        return result('blocked','This is an App Store installation. It does not need development-profile renewal.')
    if has_pending_update(serial,bundle):
        return result('blocked','Review the interrupted update in App Manager first. Both originals are retained.')
    if version=='Unknown' or build=='Unknown':
        return result('blocked','The installed version or build is unavailable. Unlock the iPhone and reload the list.')
    if row.get('profileRenewable'):
        _,team,_=direct_profile_choice(bundle,meta,profiles,serial,identities)
        key_status='Keychain · compatible signing identity found'
        return result('profile','A compatible profile and signing key are available. Request a newer profile for this app only. No IPA is needed and the app will not be reinstalled.')
    if row.get('renewalMethod')=='iphone' and row.get('profileExpiry',0)>datetime.now(timezone.utc).timestamp():
        return result('phone','Refresh LiveContainer on the iPhone with its built-in SideStore. Connect to Wi-Fi and the SideStore VPN first.')
    folder=library_folder(serial,bundle)
    if folder.is_symlink() or library_root().is_symlink():
        return result('blocked','The IPA Library path is a symbolic link. Restore its original folder before renewing.')
    saved=library_entry(serial,bundle)
    if saved:
        record,archive=saved
        team=record['team']
        signer=next((t for t in teams if t['id']==team and t['identity']==record['identity']),None)
        if not signer:
            key_status='Keychain · original managed signing key missing'
            search=renewal_search(bundle,version,build,team,include_ipa=False)
            return result('blocked','Keep the installed app. The IPA Library has a record for this app. Restore its original Apple Development certificate and private key, then check again.')
        key_status='Keychain · saved signing identity found'
        try:
            if record['version']!=version or record_build(record,archive)!=build or file_digest(archive)!=record['sha256']:
                raise DeviceError('The managed archive differs from its saved checksum or the installed build. Restore the matching library record first.')
            failure=smart_ipa_executable_error(archive)
            if failure:raise DeviceError(failure)
            if row.get('profileExpiry') is None:
                unknown_renewal_evidence(bundle,meta,profiles,serial,record,signer)
                return result('recover','Expiry is unknown. The original key, saved IPA and installed signing evidence match. Verify them again before requesting an iOS upgrade.',digest=record['sha256'])
            ensure_managed_rename_identity(bundle,meta,profiles,serial,team,
                dict(signingIdentity=record['identity'],signingIdentifier=record['identifier']))
            return result('cached','The original signing key and saved IPA match this installation. Use the verified archive for renewal if the profile alone cannot be refreshed.',digest=record['sha256'])
        except (DeviceError,OSError,ValueError) as exc:
            return result('blocked',str(exc).removeprefix('Rename: '))
    if os.path.lexists(folder/'entry.json'):
        return result('blocked','The managed IPA or its record is missing or damaged. Restore the IPA Library backup before retrying.')
    try:
        _,_,old,identifier,team,identity,_=external_target(bundle,{bundle:meta},profiles,serial)
        original_available=identity in available
        same_team=any(t['id']==team for t in teams)
        key_status=('Keychain · original signing identity found' if original_available else
                    'Keychain · another key from the original Team is available' if same_team else
                    'Keychain · no valid signing key for this Team')
        if not same_team:
            search=renewal_search(bundle,version,build,team)
            return result('blocked','Keep the installed app. Restore the original signing identity for Team '+team+' in Keychain and check again. A matching IPA alone cannot authorize renewal.')
        linked_entitlements(bundle,meta,old,profiles,serial)
    except DeviceError as exc:
        if team and not original_available:
            search=renewal_search(bundle,version,build,team,include_ipa=False)
        return result('blocked',str(exc))
    linked=linked_ipa_entry(serial,bundle)
    if linked and not chosen:
        record,archive=linked
        if (record['version'],record['linkedBuild'],record['identifier'],record['team'],record['identity'])==(version,build,identifier,team,identity):
            try:
                source,omitted=renewal_source(archive,bundle,version,build,team)
                if source==record['original'] and file_digest(archive)==record['sha256']:
                    linked_entitlements(bundle,meta,old,profiles,serial,source)
                    if not original_available:
                        search=renewal_search(bundle,version,build,team,include_ipa=False)
                    if set(omitted)==set(record.get('removedExtensions') or []):
                        return result('linked','The linked IPA, Apple Team and installed entitlements match. Re-sign the saved copy using a valid key from the original Team.',digest=record['sha256'])
                    return result('found','The linked IPA needs your approval to omit source extensions before renewal.',path=str(archive),digest=record['sha256'],omissions=omitted)
            except (DeviceError,OSError,ValueError):
                pass
    if not chosen:
        search=renewal_search(bundle,version,build,team,include_backups=not original_available)
        if len(search['ipas'])>1:
            return result('choose','Multiple IPA files match this installation. Select a trusted copy for review.')
        if not search['ipas']:
            return result('choose','No matching IPA was found in the locations checked. A key from the same Team can re-sign the exact installed version and build.')
        chosen=search['ipas'][0]
    try:
        source,omitted=renewal_source(chosen,bundle,version,build,team)
        digest=file_digest(Path(chosen))
    except (DeviceError,OSError,ValueError,TypeError,KeyError,zipfile.BadZipFile,RuntimeError) as exc:
        return result('choose',str(exc))
    try:
        linked_entitlements(bundle,meta,old,profiles,serial,source)
    except DeviceError as exc:
        return result('blocked',str(exc))
    return result('found','Check that you trust this IPA. Its identifier, version and build match. Linking saves a copy locally and leaves the installed app unchanged.',path=str(chosen),digest=digest,omissions=omitted)


async def read_smart_renewal(args,serial,connect,proxy_type):
    bundle=validate_bundle_id(args.bundle)
    emit('progress',text='Checking installed app, development profile and Keychain…')
    async with await asyncio.wait_for(connect(serial=serial,connection_type='USB',pair_timeout=20,autopair=False),30) as lock:
        if lock.udid!=serial:raise DeviceError('The connected iPhone changed. Reload App Manager.')
        mode=await asyncio.wait_for(lock.get_developer_mode_status(),5) if lock.has_developer_mode else None
        async with proxy_type(lockdown=lock) as proxy:
            raw=await asyncio.wait_for(proxy.get_apps(application_type='User'),15)
            raw=await recovery_lookup(proxy,bundle,raw)
        profiles=await read_device_profiles(lock)
    raw={bundle:raw.get(bundle)}
    rows=normalize_apps(raw)
    if not rows or rows[0]['version']!=args.app_version:
        raise DeviceError('Selected app or version changed. Reload App Manager.')
    if args.source_build and text_value(raw[bundle].get('CFBundleVersion'),'Unknown')!=args.source_build:
        raise DeviceError('The installed build changed. Check the app again.')
    identities=await local_renewal_identities(strict=True)
    row=annotate_library(annotate_profile_expiry(rows,raw,profiles,serial,identities),serial,raw)[0]
    teams=[]
    if (mode is not False and not row.get('profileRenewable') and row.get('renewalMethod')!='iphone'
            and not row.get('updatePending') and not raw[bundle].get('IsAppStoreVendable') and not raw[bundle].get('iTunesMetadata')):
        saved=library_entry(serial,bundle)
        teams=await signing_teams(saved[0]['identity'] if saved else None)
    plan=await asyncio.to_thread(smart_renewal_plan,serial,row,raw[bundle],profiles,identities,teams,mode,args.path)
    emit('smart-renew',smartRenewal=plan)


async def run_action(args):
    if args.action in ('account-login','account-logout'):
        await account_action(args)
        return
    DIRECT_ACCOUNT.set(bool(getattr(args,'apple_account',False)))
    if args.action == 'inspect':
        emit('ipa', ipa=inspect_ipa(args.path))
        return
    if args.action == 'teams':
        emit('teams', teams=await signing_teams(getattr(args, 'preferred_identity', None),all_identities=True))
        return
    if args.action == 'authorize-signing':
        await authorize_signing(args.team, args.preferred_identity)
        return
    from pymobiledevice3.usbmux import list_devices
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    from pymobiledevice3.services.streaming_zip_conduit import StreamingZipConduitService
    if args.action in ('install', 'uninstall', 'sign', 'quick-install', 'renew', 'renew-all', 'link-ipa', 'renew-linked', 'file-list', 'file-download', 'file-upload', 'logs', 'battery', 'duplicate', 'rename-app', 'update-apps', 'review-update', 'backup', 'restore', 'crash-list', 'crash-view', 'crash-export') and not args.device:
        raise DeviceError('Refresh device information before changing installed apps.')
    serial = choose_usb(await asyncio.wait_for(list_devices(), 5), args.device)
    if args.action=='smart-renew':
        if not args.device or not args.app_version or not args.bundle or args.approve_provisioning or args.auto_renew:
            raise DeviceError('Smart Renew requires an installed app and a trusted iPhone. This check is read-only.')
        await read_smart_renewal(args,serial,create_using_usbmux,InstallationProxyService)
        return
    if args.action=='smart-sign':
        if not args.device:raise DeviceError('Refresh the trusted iPhone first.')
        await read_smart_sign(args,serial,create_using_usbmux,InstallationProxyService)
        return
    if args.action=='signing-doctor':
        lines=['USB: selected iPhone detected']
        try:
            teams=await signing_teams(getattr(args,'preferred_identity',None))
            lines.append('Keychain: '+('Apple Development identity available' if teams else 'no usable Apple Development identity'))
        except Exception:
            lines.append('Keychain: unable to enumerate development keys')
        try:
            async with await asyncio.wait_for(create_using_usbmux(serial=serial,connection_type='USB',pair_timeout=20,autopair=False),30) as lock:
                if lock.udid!=serial:raise DeviceError('Device identity changed.')
                state=await asyncio.wait_for(lock.get_developer_mode_status(),5) if lock.has_developer_mode else None
                lines.append('Developer Mode: '+('enabled' if state is True else 'disabled' if state is False else 'not reported'))
        except Exception:
            lines.append('USB pairing: unlock and trust the iPhone, then refresh')
        if DIRECT_ACCOUNT.get():
            lines.append('Open Apple Accounts to sign in or check a Team. This check does not register a device or request a profile.')
            emit('doctor',text='\n'.join(lines));return
        try:
            with tempfile.TemporaryDirectory(prefix='unimirror-doctor-') as tmp:
                project=make_provision_project(tmp)
                argv=['-project',str(project),'-scheme','QuickProvision']
                await xcode_device_preflight(argv,serial,os.environ)
            lines.extend(['Xcode first-launch setup: ready','iOS SDK: available','iOS build destination: matched exact USB device'])
        except (DeviceError,OSError,TimeoutError) as exc:
            lines.append('Xcode: '+str(getattr(exc,'code','check_failed')))
            lines.append('Open Xcode > Settings > Components and Window > Devices and Simulators. Finish device preparation; if CoreDevice fails, run Apple first-launch/component repair or reinstall compatible Xcode.')
        lines.append('Apple Account, Team registration and profile issuance are not verified by a read-only check.')
        emit('doctor',text='\n'.join(lines));return
    candidate = inspect_ipa(args.path) if args.action in ('install', 'quick-install') else None
    if candidate and candidate['bundleID'] != args.bundle:
        raise DeviceError('IPA changed since inspection. Choose the file again.')
    if args.action == 'uninstall':
        validate_bundle_id(args.bundle)
    emit('progress', text='Connecting to the selected iPhone…')
    if args.action=='link-ipa':
        await link_existing_ipa(args,serial,list_devices,create_using_usbmux,InstallationProxyService)
        return
    if args.action=='renew-linked':
        await renew_linked_ipa(args,serial,list_devices,create_using_usbmux,InstallationProxyService,
                               lambda percent: None)
        return
    if args.action=='refresh-iphone':
        await refresh_on_iphone(args,serial,list_devices,create_using_usbmux,InstallationProxyService)
        return
    if args.action=='review-update':
        await review_pending_update(args,serial,list_devices,create_using_usbmux,InstallationProxyService)
        return
    if args.action=='update-apps':
        await managed_update_apps(args,serial,list_devices,create_using_usbmux,InstallationProxyService,lambda percent: None)
        return
    if args.action=='rename-app':
        await rename_installed_app(args,serial,list_devices,create_using_usbmux,InstallationProxyService,lambda percent: None)
        return
    if args.action=='duplicate':
        def duplicate_progress(percent):
            if isinstance(percent,(int,float)) and 0<=percent<=100:
                emit('progress',text='Installing separate copy…',percent=90+float(percent)/10)
        await duplicate_app(args,serial,list_devices,create_using_usbmux,InstallationProxyService,duplicate_progress)
        return
    if args.action in ('renew', 'renew-all'):
        def renewal_progress(percent):
            if isinstance(percent, (int, float)) and 0 <= percent <= 100:
                emit('progress', text='USB verified · iOS installing renewal…', percent=90 + float(percent) / 10)
        await renew_apps(args, serial, list_devices, create_using_usbmux, InstallationProxyService, renewal_progress)
        return
    if args.action == 'quick-install':
        if not args.approve_provisioning:
            raise DeviceError('Confirm Quick Install and Apple provisioning before continuing.')
        async with await asyncio.wait_for(create_using_usbmux(serial=serial, connection_type='USB', pair_timeout=20), 30) as lockdown:
            if lockdown.udid != serial:
                raise DeviceError('Device identity changed. Refresh App Manager.')
            if lockdown.has_developer_mode and not await asyncio.wait_for(lockdown.get_developer_mode_status(), 5):
                raise DeviceError('Enable Developer Mode on this iPhone and refresh before Quick Install.')
        def verified_progress(percent):
            if isinstance(percent, (int, float)) and 0 <= percent <= 100:
                emit('progress', text='USB verified · iOS installing…', percent=90 + float(percent) / 10)
        if getattr(args,'new_copy',False):args.clone=uuid.uuid4().hex
        await install_and_remember(args, serial, list_devices, create_using_usbmux, verified_progress)
        emit('installed',installedBundle=quick_requested_bundle(args),librarySaved=bool(args.remember))
        return
    # Unattended checks must never start a new trust/pairing prompt.
    expiry_only = args.action == 'snapshot' and getattr(args, 'expiry_only', False)
    pairing = {'autopair': False} if expiry_only or (args.action == 'snapshot' and getattr(args, 'already_paired', False)) else {}
    async with await asyncio.wait_for(create_using_usbmux(serial=serial, connection_type='USB', pair_timeout=20, **pairing), 30) as lockdown:
        # Check both transport enumeration and the paired endpoint, never a Wi-Fi device.
        if lockdown.udid != serial:
            raise DeviceError('Device identity changed. Refresh App Manager.')
        if args.action in ('backup','restore'):
            await backup_operation(lockdown,args,serial,InstallationProxyService)
            return
        if args.action in ('crash-list','crash-view','crash-export'):
            await crash_operation(lockdown,args)
            return
        if args.action in ('file-list','file-download','file-upload'):
            await file_operation(lockdown,args)
            return
        if args.action=='logs':
            await live_logs(lockdown,args.query)
            return
        if args.action=='battery':
            battery=await optional_value(lockdown,'com.apple.mobile.battery','BatteryCurrentCapacity')
            charging=await optional_value(lockdown,'com.apple.mobile.battery','BatteryIsCharging')
            emit('battery',battery=battery if type(battery) is int and 0<=battery<=100 else None,
                 charging=charging if type(charging) is bool else None)
            return
        if args.action == 'snapshot':
            info = await device_info(lockdown, serial)
            async with InstallationProxyService(lockdown=lockdown) as proxy:
                raw = await proxy.get_apps(application_type='User')
                apps = normalize_apps(raw)
            fresh=None if expiry_only else await reconcile_pending_updates(lockdown,apps,serial,InstallationProxyService)
            if fresh is not None:
                raw=fresh;apps=normalize_apps(raw)
            apps = await device_profile_expiry(lockdown, apps, raw, serial)
            if getattr(args, 'icons', False):
                apps = await device_icons(lockdown, apps)
            emit('snapshot', device=info, apps=annotate_library(apps,serial,raw))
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
    limit = 2400 * min(32, max(1, len(getattr(args, 'renew_bundle', []) or []))) if args.action == 'renew-all' else (2400 * min(32,max(1,len(getattr(args,'update_target',[]) or []))) if args.action=='update-apps' else 2400 if args.action in ('quick-install', 'renew','renew-linked','duplicate','rename-app') else (1800 if args.action in ('install', 'sign','link-ipa','file-download','file-upload','backup','restore','crash-list','crash-export') else 120))
    if args.action=='account-login':limit=600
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
    if action in ('account-login','account-logout') and not isinstance(exc,(AccountOperationFailed,AccountSessionRequired)):
        return 'Apple Account operation could not complete. Check your connection and Keychain.'
    if isinstance(exc, DeviceError):
        return str(exc)[:4000]
    # Exception messages are shown locally only; never include the environment,
    # traceback, pairing records or raw exception attributes.
    raw = ' '.join(str(exc).split())[:1200]
    detail = f'{kind}: {raw}' if raw else kind
    lower = raw.casefold()
    if kind in ('AppInstallError', 'StreamingZipConduitError', 'InstallCoordinationError'):
        if any(code in lower for code in ('applicationverificationfailed', '0xe8008001', '0xe8008015', '0xe8008018', 'provisioning profile', 'signature', 'code signing', 'entitlement')):
            hint = ('iOS could not verify the existing signature, provisioning profile or entitlements. '
                    'Use an IPA legitimately signed for this iPhone. Use Quick Install for a fresh development signature or choose Sign IPA in Advanced. No background renewal is performed.')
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
    parser.add_argument('action', choices=['account-login','account-logout','check', 'snapshot', 'inspect', 'install', 'uninstall', 'sign', 'teams', 'smart-sign', 'smart-renew', 'signing-doctor', 'quick-install', 'authorize-signing', 'renew', 'renew-all', 'link-ipa', 'renew-linked', 'refresh-iphone', 'file-list', 'file-download', 'file-upload', 'logs', 'battery', 'duplicate', 'rename-app', 'update-apps', 'review-update', 'backup', 'restore', 'crash-list', 'crash-view', 'crash-export'])
    parser.add_argument('--phone-route',choices=('shortcut','sidestore'))
    parser.add_argument('--path')
    parser.add_argument('--device')
    parser.add_argument('--bundle')
    parser.add_argument('--profile')
    parser.add_argument('--output')
    parser.add_argument('--new-bundle')
    parser.add_argument('--team')
    parser.add_argument('--preferred-identity')
    parser.add_argument('--approve-provisioning', action='store_true')
    parser.add_argument('--allow-reduced', action='store_true')
    parser.add_argument('--extension-selection', help='JSON array of explicitly omitted extension bundle IDs; [] keeps all.')
    parser.add_argument('--omit-linked-extensions',action='store_true',help='Explicitly omit selectable source extensions on manual linked renewal when no installed extension profiles exist.')
    parser.add_argument('--remember', action='store_true')
    parser.add_argument('--new-copy',action='store_true')
    parser.add_argument('--display-name')
    parser.add_argument('--version-override')
    parser.add_argument('--build-override')
    parser.add_argument('--auto-renew', action='store_true')
    parser.add_argument('--auto-renew-hours', type=int, choices=AUTO_RENEW_HOURS, default=24)
    parser.add_argument('--profile-only',action='store_true',help='Refresh only the exact installed profile; never reinstall.')
    parser.add_argument('--repair-profile-folder',action='store_true')
    parser.add_argument('--app-version')
    parser.add_argument('--source-build')
    parser.add_argument('--renewal-sha256')
    parser.add_argument('--update-target',action='append',default=[])
    parser.add_argument('--approve-restore',action='store_true')
    parser.add_argument('--icons', action='store_true')
    parser.add_argument('--already-paired', action='store_true', help='Snapshot an already trusted USB device without prompting to pair.')
    parser.add_argument('--expiry-only', action='store_true', help='Read profiles without pairing or reconciling updates.')
    parser.add_argument('--scope',choices=['photos','documents'])
    parser.add_argument('--remote')
    parser.add_argument('--page',type=int,default=0)
    parser.add_argument('--query')
    parser.add_argument('--renew-bundle', action='append', default=[])
    parser.add_argument('--developer', action='store_true')
    parser.add_argument('--streaming', action='store_true')
    parser.add_argument('--apple-account',action='store_true')
    parser.add_argument('--auth-provider', choices=('auto','local',*REMOTE_ANISETTE_SERVERS), default='local')
    parser.add_argument('--account-team',action='append',default=[],help='Local Team ids for matching the prior provider on sign-in.')
    parser.add_argument('--parent', type=int, default=0)
    args = parser.parse_args(argv)
    try:
        if importlib.metadata.version('pymobiledevice3') != VERSION:
            raise DeviceError('Wrong bundled USB library version.')
        if args.action == 'check':
            from cryptography import x509
            if not callable(x509.load_der_x509_certificate):
                raise DeviceError('Missing certificate parser.')
            from pymobiledevice3.lockdown import create_using_usbmux
            from pymobiledevice3.services.installation_proxy import InstallationProxyService
            from pymobiledevice3.services.streaming_zip_conduit import StreamingZipConduitService
            from pymobiledevice3.services.afc import AfcService
            from pymobiledevice3.services.misagent import MisagentService
            if not all(callable(x) for x in (create_using_usbmux, InstallationProxyService.get_apps, MisagentService.copy_all, MisagentService.install,
                                            InstallationProxyService.send_package, InstallationProxyService.uninstall,
                                            StreamingZipConduitService.install, AfcService.makedirs, AfcService.fopen,
                                            AfcService.fwrite, AfcService.fread, AfcService.fclose,
                                            AfcService.stat, AfcService.rm_single)):
                raise DeviceError('Missing device-manager library entrypoints.')
        else:
            if args.action in ('inspect', 'install', 'sign', 'quick-install','update-apps','link-ipa','smart-sign') and not args.path:
                raise DeviceError('Choose an IPA file.')
            if args.action in ('install', 'uninstall', 'sign', 'quick-install', 'renew','link-ipa','renew-linked','duplicate','rename-app','update-apps','review-update','backup','restore') and not args.bundle:
                raise DeviceError('Missing application identifier.')
            if args.action == 'sign' and not (args.profile and args.output and args.new_bundle):
                raise DeviceError('Choose a profile, new IPA output and matching bundle identifier.')
            if args.display_name is not None:
                if args.action not in ('quick-install','sign','rename-app','duplicate'):raise DeviceError('Display name applies only when signing an IPA.')
                args.display_name=validated_display_name(args.display_name)
            if args.version_override is not None or args.build_override is not None:
                if args.action not in ('quick-install','sign'):raise DeviceError('Version overrides apply only when signing an IPA.')
                validated_version(args.version_override);validated_version(args.build_override)
            if args.new_copy and args.action!='quick-install':raise DeviceError('Separate copy requires Quick Install.')
            args.remove_extensions=None
            if args.extension_selection is not None:
                if args.action not in ('quick-install','sign','update-apps'):
                    raise DeviceError('Extension selection applies only to signing an IPA.')
                try:
                    selection=json.loads(args.extension_selection)
                except ValueError as exc:
                    raise DeviceError('Invalid extension selection.') from exc
                if not isinstance(selection,list):
                    raise DeviceError('Invalid extension selection.')
                args.remove_extensions=validated_removed_extensions(selection)
            if args.renewal_sha256 is not None and (args.action not in ('link-ipa','renew','renew-linked') or not re.fullmatch('[a-f0-9]{64}',args.renewal_sha256) or not args.app_version or not args.source_build or args.auto_renew or args.profile_only):
                raise DeviceError('Invalid Smart Renew archive confirmation.')
            if args.profile_only and (args.action!='renew' or not args.approve_provisioning or not args.app_version or not args.source_build or args.auto_renew):
                raise DeviceError('Profile-only renewal requires a confirmed installed version/build.')
            if args.repair_profile_folder and (args.action not in ('renew','renew-all') or args.auto_renew or not args.approve_provisioning):
                raise DeviceError('Moving misplaced IPA files requires an explicitly approved manual renewal.')
            if args.action == 'rename-app' and (not args.display_name or not args.app_version or not args.approve_provisioning):
                raise DeviceError('Confirm the new display name and target app.')
            if args.action=='review-update' and (not args.device or not args.approve_provisioning):
                raise DeviceError('Confirm the interrupted update review first.')
            if args.omit_linked_extensions and args.action!='link-ipa':
                raise DeviceError('Linked extension choice applies only to Link Existing IPA.')
            if args.action in ('link-ipa','renew-linked'):
                if not args.device or not args.app_version or args.auto_renew or args.team or args.preferred_identity or args.new_bundle:
                    raise DeviceError('Select the installed app and device. Linked renewal uses the original Apple Team only.')
                if args.action=='renew-linked' and not args.approve_provisioning:
                    raise DeviceError('Explicitly confirm manual linked IPA renewal and Apple provisioning.')
            if args.action=='update-apps':
                if not args.device or not args.approve_provisioning or args.team or args.new_bundle or args.preferred_identity:
                    raise DeviceError('Confirm the device and existing apps; updates use their saved signing identities.')
                update_version_key(args.app_version);update_version_key(args.source_build)
                parse_update_targets(args.update_target)
            if args.action == 'quick-install':
                quick_requested_bundle(args)
                if not args.device or not args.approve_provisioning:
                    raise DeviceError('Confirm the target iPhone and Apple provisioning first.')
            if args.action in ('backup','restore') and not args.app_version:
                raise DeviceError('Refresh app version before backup or restore.')
            # Never inherit a remote device override from a shell environment.
            for key in tuple(os.environ):
                if key.startswith('PYMOBILEDEVICE3_'):
                    os.environ.pop(key, None)
            asyncio.run(with_parent(args))
        emit('done')
        return 0
    except Exception as exc:
        emit('error', text=describe_error(exc, args.action), code=getattr(exc,'code',None) if isinstance(exc,PROVISIONING_BLOCKERS+(ProfileFolderRepairRequired,ProfileNotExtended,InstallReadbackUnverified,PhoneRefreshUnverified)) else None)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

