#!/usr/bin/env bash
# Undo the ios-signing action: restore the user's keychain search list and
# delete the temporary keychain and export options.
if [ -f "$RUNNER_TEMP/keychains-before" ]; then
  xargs security list-keychains -d user -s < "$RUNNER_TEMP/keychains-before"
fi
security delete-keychain "$RUNNER_TEMP/signing.keychain-db" 2>/dev/null || true
rm -f "$RUNNER_TEMP/dist.p12" ios/ExportOptions.plist
