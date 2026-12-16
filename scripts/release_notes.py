"""Publish only the current verified build; keep release descriptions version-specific.

The release workflow has already checked the downloaded archive's SHA-256.
Historical cleanup changes titles and notes only, never tags or assets.
"""
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TAG_PATTERN = r'v(?:0|[1-9][0-9]{0,7})\.(?:0|[1-9][0-9]{0,7})\.(?:0|[1-9][0-9]{0,7})'
HISTORY = ('v1.2.1', 'v1.3.0')
HISTORY_MIGRATION = 'v1.3.1'


def read_notes(tag, root=ROOT):
    if not re.fullmatch(TAG_PATTERN, tag):
        raise ValueError('Invalid release tag')
    header, separator, body = (root / 'releases' / f'{tag}.md').read_text(encoding='utf-8').partition('\n')
    prefix = f'# {"Unimirror" if tuple(map(int, tag[1:].split("."))) >= (2,2,0) else "iPhoneMirror"} {tag} — '
    if not separator or not header.startswith(prefix) or not header[len(prefix):].strip() or not body.strip():
        raise ValueError(f'Missing version-specific title or notes for {tag}')
    return header[2:], body.strip() + '\n'


def current_tag(root=ROOT):
    with (root / 'Info.plist').open('rb') as f:
        tag = 'v' + plistlib.load(f)['CFBundleShortVersionString']
    if not re.fullmatch(TAG_PATTERN, tag):
        raise ValueError('Invalid Info.plist version')
    return tag


def exists(tag, root):
    return subprocess.run(['gh', 'release', 'view', tag], cwd=root,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def publish(root=ROOT):
    tag = current_tag(root)
    title, notes = read_notes(tag, root)
    if exists(tag, root):
        print(f'{tag} is already published; assets are unchanged.')
        return
    sha = os.environ.get('GITHUB_SHA', '')
    if not re.fullmatch(r'[0-9a-f]{40}', sha):
        raise ValueError('Missing or invalid build commit SHA')
    assets = ['dist/iPhoneMirror-macos-arm64.zip', 'dist/SHA256SUMS.txt']
    if tuple(map(int,tag[1:].split('.'))) >= (2,2,0):
        assets.insert(0,'dist/Unimirror-macos-arm64.zip')
    if any(not (root / asset).is_file() or (root / asset).stat().st_size <= 0 for asset in assets):
        raise ValueError('Verified release assets are missing or empty')
    subprocess.run(['gh', 'release', 'create', tag, *assets, '--target', sha,
                    '--title', title, '--notes', notes], cwd=root, check=True)


def refresh_history(root=ROOT):
    # One migration only. Never create historical releases or point their tags
    # at the current build. The successful v1.3.1 publication is a prerequisite.
    if current_tag(root) != HISTORY_MIGRATION:
        print('Historical release-note migration does not apply to this version.')
        return
    if not exists(HISTORY_MIGRATION, root):
        raise RuntimeError('Publish the current build before refreshing release history')
    metadata = [(tag, *read_notes(tag, root)) for tag in HISTORY]
    for tag, title, notes in metadata:
        if not exists(tag, root):
            print(f'Skip {tag}: no published release to edit.')
            continue
        subprocess.run(['gh', 'release', 'edit', tag, '--title', title, '--notes', notes],
                       cwd=root, check=True)


def main():
    if sys.argv[1:] == ['publish']:
        publish()
    elif sys.argv[1:] == ['refresh-history']:
        refresh_history()
    else:
        raise SystemExit('Usage: release_notes.py publish|refresh-history')


if __name__ == '__main__':
    main()
