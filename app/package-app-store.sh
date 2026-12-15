#!/bin/zsh
# package-app-store.sh — build the Mac App Store flavor of Kept and wrap it in
# the installer package App Store Connect takes.
#
# It builds with Kept's real identifier, signs with your Apple Distribution
# certificate and the Mac App Store provisioning profile, and signs the package
# with your Mac Installer Distribution certificate. It uploads nothing: send
# dist/Kept-<version>-app-store.pkg with the Transporter app.
#
# The result can't be opened on this Mac to try it. A build signed for the
# store only runs once the store, or TestFlight, has delivered it. To try the
# sandboxed Kept here, use `KEPT_APP_STORE=1 ./build.sh --no-install`, which
# makes a test build with an identifier of its own.
#
# Needs, from developer.apple.com → Certificates, Identifiers & Profiles:
#   - an "Apple Distribution" certificate
#   - a "Mac Installer Distribution" certificate
#   - a "Mac App Store Connect" provisioning profile for com.chipcressman.Kept,
#     saved as app/KeptAppStore.provisionprofile (or named in
#     KEPT_APP_STORE_PROFILE)
set -euo pipefail

APP_DIR="${0:A:h}"
BUNDLE="$APP_DIR/.build/app-store/Kept.app"
DIST="$APP_DIR/dist"
PROFILE="${KEPT_APP_STORE_PROFILE:-$APP_DIR/KeptAppStore.provisionprofile}"

APP_IDENTITY="$(security find-identity -v -p codesigning \
    | grep -oE '"(Apple Distribution|3rd Party Mac Developer Application): [^"]*"' \
    | head -1 | tr -d '"' || true)"
PKG_IDENTITY="$(security find-identity -v \
    | grep -oE '"(3rd Party Mac Developer Installer|Mac Installer Distribution): [^"]*"' \
    | head -1 | tr -d '"' || true)"
if [[ -z "$APP_IDENTITY" ]]; then
    echo "!!  No \"Apple Distribution\" identity in the keychain."
    exit 1
fi
if [[ -z "$PKG_IDENTITY" ]]; then
    echo "!!  No \"Mac Installer Distribution\" identity in the keychain."
    exit 1
fi
if [[ ! -f "$PROFILE" ]]; then
    echo "!!  No Mac App Store provisioning profile at $PROFILE."
    exit 1
fi

echo "==> Building with '$APP_IDENTITY'"
KEPT_APP_STORE=1 KEPT_APP_STORE_ID=com.chipcressman.Kept KEPT_RELEASE=1 \
    KEPT_REQUIRE_PROFILE=1 KEPT_PROVISIONING_PROFILE="$PROFILE" \
    KEPT_SIGN_IDENTITY="$APP_IDENTITY" "$APP_DIR/build.sh" --no-install

# The state a Mac that ran the direct download carries into the sandbox.
# build.sh adds it for the real identifier; a package without it would make
# that Mac's first backup copy the whole library again.
if [[ ! -f "$BUNDLE/Contents/Resources/container-migration.plist" ]]; then
    echo "!!  The build has no container-migration.plist."
    exit 1
fi

# App Store Connect refuses a package holding any file with the quarantine
# attribute (error 91109), and only says so after the upload.
QUARANTINED="$(xattr -r "$BUNDLE" 2>/dev/null | grep 'com\.apple\.quarantine' | head -3 || true)"
if [[ -n "$QUARANTINED" ]]; then
    echo "!!  Files in the build carry com.apple.quarantine:"
    echo "$QUARANTINED"
    exit 1
fi

PLIST="$BUNDLE/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")"
mkdir -p "$DIST"
PKG="$DIST/Kept-$VERSION-app-store.pkg"
rm -f "$PKG"
echo "==> Packaging with '$PKG_IDENTITY'"
productbuild --component "$BUNDLE" /Applications --sign "$PKG_IDENTITY" "$PKG"
pkgutil --check-signature "$PKG" | head -3

echo "==> Done: $PKG"
echo "    Upload it with the Transporter app. Nothing was uploaded."
