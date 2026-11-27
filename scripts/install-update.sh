#!/bin/bash
# Invoked from the running app only after release verification and consent.
set -euo pipefail
pid="$1"; app="$2"; incoming="$3"; stage="$4"
[[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 && "$app" == *.app && "$incoming" == "$stage/extracted/iPhoneMirror Unified.app" && "$stage" == "$(dirname "$app")"/.iPhoneMirror-update-* ]]
# Read the script before replacing its containing bundle; wait for shutdown.
for ((i=0;i<240;i++)); do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.25
done
if kill -0 "$pid" 2>/dev/null; then echo 'Old app did not exit; no replacement made.'; exit 1; fi
[[ -d "$app" && -d "$incoming" ]]
/usr/bin/codesign --verify --deep --strict "$incoming"
backup="$stage/previous.app"
mv "$app" "$backup"
if ! mv "$incoming" "$app"; then mv "$backup" "$app"; /usr/bin/open "$app"; exit 1; fi
if ! /usr/bin/open -n "$app"; then
  mv "$app" "$stage/failed.app"; mv "$backup" "$app"; /usr/bin/open "$app"; exit 1
fi
# Keep rollback copy and log; do not remove quarantine or change Gatekeeper.
rm -f "$stage/release.zip"
echo "Previous app retained in $backup"
