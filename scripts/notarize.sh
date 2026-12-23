#!/bin/zsh
# notarize.sh <app or dmg>: has Apple check it and attaches the result, so macOS opens it without a warning,
# also offline. A disk image is signed first. Needs the Developer ID and the "pluck-notary" login.
set -euo pipefail
ITEM="${1:?usage: notarize.sh <app or dmg>}"
WORK=$(mktemp -d)
trap 'rm -rf "${WORK:?}"' EXIT
if [[ "$ITEM" == *.app ]]; then
  UPLOAD="$WORK/app.zip"
  ditto -c -k --keepParent "$ITEM" "$UPLOAD"
else
  UPLOAD="$ITEM"
  SIGN_ID="$(security find-identity -v -p codesigning | awk '/Developer ID Application: .*\(K9X9J44FQ6\)/ {print $2; exit}')"
  codesign --force --timestamp --sign "${SIGN_ID:?no Developer ID in the keychain}" "$ITEM"
fi
# (notarytool can exit 0 on "Invalid": the status in its answer decides.)
xcrun notarytool submit "$UPLOAD" --keychain-profile pluck-notary --wait --timeout 1h --output-format plist > "$WORK/answer.plist"
STATUS=$(/usr/libexec/PlistBuddy -c "Print :status" "$WORK/answer.plist")
if [[ "$STATUS" != Accepted ]]; then
  echo "Apple's answer for $ITEM: $STATUS" >&2
  xcrun notarytool log "$(/usr/libexec/PlistBuddy -c "Print :id" "$WORK/answer.plist")" --keychain-profile pluck-notary >&2 || true
  exit 1
fi
xcrun stapler staple -q "$ITEM"
xcrun stapler validate -q "$ITEM"
echo "Notarized $ITEM"
