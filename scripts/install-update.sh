#!/bin/bash
# Invoked from the running app only after release verification and consent.
set -euo pipefail
fail() { printf '%s\n' "$1" >&2; exit 1; }
if [ "$#" -ne 4 ]; then fail 'Invalid installer arguments.'; fi
pid="$1"; app="$2"; incoming="$3"; stage="$4"
# Explicit exits: do not rely on errexit for compound tests in macOS Bash 3.2.
# kill -0 0 and negative PIDs address a process group, not the app.
case "$pid" in
  ''|*[!0-9]*|0*|1) fail 'Invalid app PID.' ;;
esac
if [ "${#pid}" -gt 10 ] || [ "$pid" -gt 2147483647 ]; then
  fail 'Invalid app PID.'
fi
if ! [[ "$app" == /*.app && "$incoming" == "$stage/extracted/iPhoneMirror Unified.app" && "$stage" == "$(dirname "$app")"/.iPhoneMirror-update-* ]]; then
  fail 'Invalid update paths.'
fi
backup="$stage/previous.app"
if ! [[ -d "$app" && -d "$incoming" && ! -L "$app" && ! -L "$incoming" && ! -L "$stage" && ! -e "$backup" && ! -L "$backup" ]]; then
  fail 'Missing or unsafe update bundle; no replacement made.'
fi
# Read the script before replacing its containing bundle; wait for shutdown.
for ((i=0;i<240;i++)); do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.25
done
if kill -0 "$pid" 2>/dev/null; then fail 'Old app did not exit; no replacement made.'; fi
if ! [[ -d "$app" && -d "$incoming" && ! -L "$app" && ! -L "$incoming" && ! -L "$stage" && ! -e "$backup" && ! -L "$backup" ]]; then
  fail 'Missing or unsafe update bundle; no replacement made.'
fi
if ! /usr/bin/codesign --verify --deep --strict "$incoming"; then
  fail 'Update code signature verification failed; no replacement made.'
fi
if ! mv "$app" "$backup"; then fail 'Unable to preserve old app; no replacement made.'; fi
if ! mv "$incoming" "$app"; then mv "$backup" "$app"; /usr/bin/open "$app"; exit 1; fi
if ! /usr/bin/open -n "$app"; then
  mv "$app" "$stage/failed.app"; mv "$backup" "$app"; /usr/bin/open "$app"; exit 1
fi
# Keep rollback copy and log; do not remove quarantine or change Gatekeeper.
rm -f "$stage/release.zip"
echo "Previous app retained in $backup"
