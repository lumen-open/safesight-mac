#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Signs an app that tools/make-app.sh built with a Developer ID, has Apple notarize it, and staples the ticket,
# so that macOS opens it on any Mac without a warning. It changes nothing but the app it is given and a zip
# beside it, installs nothing, and holds no secret: the signing key stays in the keychain, and the notary
# sign-in is a keychain profile the owner of the Apple Developer account saved once, by hand, with
#     xcrun notarytool store-credentials PROFILE
# This script is the only place in the repository that talks to Apple, and it sends only the signed app.
#
# Usage: tools/sign-and-notarize.sh APP "Developer ID Application: NAME (TEAMID)" PROFILE
#
# It refuses a lab build (an identifier ending in .lab.testing): the stand-in never leaves a developer's test Mac.
set -eu
cd "$(dirname "$0")/.."
app="${1:?the app to sign, for example .build-testing/SafeSight Mac Testing.app}"
identity="${2:?the Developer ID Application identity, as security find-identity -v -p codesigning shows it}"
profile="${3:?the notarytool keychain profile name}"

[ -d "$app" ] || { echo "no app at $app"; exit 1; }
case "$identity" in
  "Developer ID Application: "*) ;;
  *) echo "the identity must be a Developer ID Application certificate"; exit 1 ;;
esac
id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
case "$id" in
  *.lab.testing) echo "$id is a lab build; it is never signed for other Macs"; exit 1 ;;
  *.testing) entitlements=packaging/Testing.entitlements ;;
  *) echo "only the Testing edition is signed by this script for now ($id)"; exit 1 ;;
esac

# The same single entitlement the ad hoc build has, the hardened runtime, and Apple's timestamp.
codesign --force --timestamp --options runtime --entitlements "$entitlements" --sign "$identity" "$app"
codesign --verify --strict --deep "$app"
got=$(codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || echo '{}')
[ "$got" = '{"com.apple.security.app-sandbox":true}' ] \
  || { echo "the signed app's entitlements are not exactly the App Sandbox: $got"; exit 1; }

zip="${app%.app}.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
xcrun notarytool submit "$zip" --keychain-profile "$profile" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
# The zip that was sent holds the app without its ticket; make the one to keep from the stapled app.
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
echo "Signed, notarized and stapled: $app"
echo "To move it to another Mac: $zip (sha256 $(shasum -a 256 "$zip" | cut -d' ' -f1))"
