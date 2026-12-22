#!/bin/zsh
# Notarize and staple a signed macOS app zip for release (We Found Adventure, LLC; Developer ID, team 48RK95NHRA).
# Usage: notarize-mac.sh <zip containing one .app>. Rewrites the zip with the stapled app.
#        notarize-mac.sh --check   only checks that the notary login works.
# Needs the notarytool keychain profile "wfa-notary" (an App Store Connect API key saved
# with `xcrun notarytool store-credentials wfa-notary`).
# Run from a GUI Terminal session: SSH sessions can't read the login keychain.
# Any failure stops with an error and leaves the zip as it was.
# Same script as Groove's tools/notarize-mac.sh.
set -euo pipefail
ZIP="${1:?usage: notarize-mac.sh <app.zip> | --check}"
PROFILE="${NOTARY_PROFILE:-wfa-notary}"
if ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null; then
  echo "can't reach Apple's notary service with the keychain profile '$PROFILE'" >&2
  exit 1
fi
[ "$ZIP" = "--check" ] && exit 0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --timeout 2h | tee "$TMP/submit.log"
if ! grep -q "status: Accepted" "$TMP/submit.log"; then
  ID="$(awk '/^ *id:/ {print $2; exit}' "$TMP/submit.log")"
  echo "Apple did not accept the app:" >&2
  xcrun notarytool log "$ID" --keychain-profile "$PROFILE" >&2 || true
  exit 1
fi
ditto -x -k "$ZIP" "$TMP/app"
APP="$(find "$TMP/app" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$APP" ] || { echo "the zip has no app" >&2; exit 1; }
xcrun stapler staple "$APP"
spctl -a -t exec -vv "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$TMP/out.zip"
mv -f "$TMP/out.zip" "$ZIP"
echo "Notarized and stapled: $ZIP"
