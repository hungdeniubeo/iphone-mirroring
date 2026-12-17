#!/bin/bash
# Build the exact checked-out source. No GitHub mutation without --publish.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:---build}" in
  --build) publish=0 ;;
  --publish) publish=1 ;;
  *) echo 'Usage: bash scripts/release-local.sh [--build|--publish]' >&2; exit 2 ;;
esac
[[ "$#" -le 1 ]] || { echo 'Specify one mode.' >&2; exit 2; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo 'Requires Apple Silicon macOS.' >&2; exit 1; }
export PATH="/opt/homebrew/bin:$PATH"
command -v uv >/dev/null || { echo 'Install uv first: brew install uv' >&2; exit 1; }
if pgrep -x iPhoneMirrorUnified >/dev/null; then
    echo 'Quit Unimirror (Cmd+Q) before building.' >&2; exit 1
fi
sha="$(git rev-parse HEAD)"
if [[ "$publish" == 1 ]]; then
    command -v gh >/dev/null || { echo 'Install GitHub CLI: brew install gh' >&2; exit 1; }
    gh auth status
    [[ "$(git symbolic-ref --short HEAD)" == main ]] || { echo 'Publish from main only.' >&2; exit 1; }
    [[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo 'Commit or restore tracked source changes first.' >&2; exit 1; }
    [[ "$(gh repo view --json nameWithOwner --jq .nameWithOwner)" == hungdeniubeo/iphone-mirroring ]] || { echo 'Unexpected GitHub repository.' >&2; exit 1; }
    git fetch origin refs/heads/main
    [[ "$sha" == "$(git rev-parse FETCH_HEAD)" ]] || { echo 'Local main differs from GitHub main. Update first.' >&2; exit 1; }
fi
uv python install 3.13
python="$(uv python find --managed-python 3.13)"
MIRROR_XCODE_SMOKE=1 PYTHON_BIN="$python" bash test.sh --all
bash build.sh --build-only
bash scripts/package-release.sh
if [[ "$publish" == 1 ]]; then
    [[ "$sha" == "$(git rev-parse HEAD)" && -z "$(git status --porcelain --untracked-files=no)" ]] || { echo 'Source changed during build; refusing publication.' >&2; exit 1; }
    git fetch origin refs/heads/main
    [[ "$sha" == "$(git rev-parse FETCH_HEAD)" ]] || { echo 'GitHub main changed during build; refusing publication.' >&2; exit 1; }
    (cd dist && shasum -a 256 -c SHA256SUMS.txt)
    tag="v$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
    refs="$(git ls-remote --tags origin "refs/tags/$tag" "refs/tags/$tag^{}")"
    if [[ -n "$refs" ]]; then
        tagged="$(printf '%s\n' "$refs" | awk -v peeled="refs/tags/$tag^{}" '$2==peeled{print $1;found=1} !first{first=$1} END{if(!found) print first}')"
        [[ "$tagged" == "$sha" ]] || { echo 'Existing version tag points to different source; refusing publication.' >&2; exit 1; }
    fi
    GITHUB_SHA="$sha" "$python" scripts/release_notes.py publish
else
    echo 'Build and packaging complete. No release was published.'
fi
